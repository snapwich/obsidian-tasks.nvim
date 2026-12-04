-- lua/obsidian-tasks/index/heading.lua
-- Markdown ATX heading detector, used by the indexer to record the heading
-- a task line sits under (upstream's `task.precedingHeader`).
--
-- v1 scope: column-0 ATX headings only (`# …` … `###### …`).  Setext headings
-- are out of scope.  This parser looks at ONE line; whether that line can be a
-- heading at all (not in the frontmatter, not in a fenced code block) is
-- util/md_structure.lua's job — callers go through md_structure.scan(lines).

local M = {}

--- Parse a single line as an ATX heading.
---
--- Returns the heading text (leading `#`s and an optional trailing closing
--- `#` sequence stripped, then trimmed) and the heading level (1-6) for a
--- heading line, or nil otherwise.  The text may be the empty string (e.g.
--- `## `).
---
--- A task line (`- [ ] …`) never matches `^#+%s`, so there is no ambiguity
--- with the task scanner.
---
--- @param line string
--- @return string|nil text
--- @return integer|nil level
function M.parse(line)
  local hashes, rest = line:match("^(#+)[ \t]+(.*)$")
  if not hashes or #hashes > 6 then
    return nil
  end
  -- Strip an ATX closing sequence: whitespace + trailing run of `#`.
  rest = rest:gsub("[ \t]+#+[ \t]*$", "")
  return vim.trim(rest), #hashes
end

-- ── Heading path ────────────────────────────────────────────────────────────
-- The chain of headings above a line: the indexer records it on every task
-- (task.heading_path) and `# nvim: group by heading path` groups by it.  Group-
-- top placement (render/note_placement.lua) computes it with the SAME two
-- functions, so a task written under a heading chain shows in the group where
-- the user typed it.

--- The heading stack after a heading of *level* with *text*: every entry at
--- *level* or deeper is closed, then the new heading is pushed.  Returns a NEW
--- list (stacks are shared by tasks and must never be changed in place).
---
--- @param stack table[]|nil  { { level = integer, text = string }, … }
--- @param level integer
--- @param text  string
--- @return table[]
function M.push(stack, level, text)
  local out = {}
  for _, h in ipairs(stack or {}) do
    if h.level < level then
      out[#out + 1] = h
    end
  end
  out[#out + 1] = { level = level, text = text }
  return out
end

--- The heading path of *stack* for `from level N`: the texts of the headings
--- at *from_level* or deeper, top-down.  Empty headings are skipped.
---
--- @param stack      table[]|nil
--- @param from_level integer|nil  default 1
--- @return string[]
function M.path(stack, from_level)
  from_level = from_level or 1
  local out = {}
  for _, h in ipairs(stack or {}) do
    if h.level >= from_level and h.text ~= "" then
      out[#out + 1] = h.text
    end
  end
  return out
end

return M
