-- lua/obsidian-tasks/render/init.lua
-- Render orchestrator: drives the query → layout → draw pipeline for every
-- ```tasks block in a buffer.
--
-- Key responsibilities:
--   • Scan buffers for ```tasks fences (has_tasks_block / find_blocks).
--   • For each block: parse query → run against index → layout → draw.
--   • Handle multi-block buffers (blocks render independently).
--   • Catch Lua exceptions and emit an INTERNAL ERROR line in place of results.
--   • Lazy index init: kick off a vault walk on first render if index is empty.
--   • Track per-buffer state in M._buffer_state (used by BufWritePost refresh).

local M = {}

-- Eagerly alias both possible require keys to the same module instance.
-- Lua's package.loaded uses the require string as the cache key, so
-- `require("obsidian-tasks.render")` and `require("obsidian-tasks.render.init")`
-- otherwise load this file twice and create two independent M tables with
-- separate _buffer_state / _lingers tables.  This caused two real bugs:
--   • P9 group_attr ctx was always {} (edit.lua used .init; tests used .render)
--   • BufDelete autocmd hit nil _lingers (autocmds used .render; init.lua's
--     buffer state lived on the other instance)
-- Setting both keys here makes the second require return this same M.
package.loaded["obsidian-tasks.render"] = M
package.loaded["obsidian-tasks.render.init"] = M

-- ── Module-level opts ─────────────────────────────────────────────────────────
-- Populated by M.configure(opts) called from init.setup().
-- Default: default_folded=true mirrors the config.lua default.
M._opts = { default_folded = true }

--- Store plugin opts for use by render_buffer / rerender_buffer.
--- Called from init.lua after opts are merged and validated.
--- @param opts table  merged plugin opts (see config.lua)
function M.configure(opts)
  M._opts = opts or {}
end

--- Record a task that should linger on the next rerender if it exits the
--- buffer's live filter set.  No-op when linger_on_filter_exit is false.
---
--- Called from cmd/{toggle,done,cancel,onHold,inProgress}.lua and from
--- render/revert.lua's classify_and_commit pass.  `bufnr` is the buffer the
--- user acted in (i.e. nvim_get_current_buf() at cmd-dispatch time), NOT the
--- source buffer the cmd writes to — only acting-buffer state can be promoted
--- to a visible linger.
---
--- @param bufnr            integer
--- @param src_path         string
--- @param src_line         integer  1-indexed source line at toggle time
--- @param source_text_hash string|nil  sha256[:16] of the source line
--- @param task             table    parsed Task post-mutation
function M._record_pending_linger(bufnr, src_path, src_line, source_text_hash, task)
  if not M._opts or M._opts.linger_on_filter_exit == false then
    return
  end
  if not src_path or not src_line then
    return
  end
  local linger_mod = require("obsidian-tasks.render.linger")
  M._pending_lingers[bufnr] = M._pending_lingers[bufnr] or {}
  table.insert(M._pending_lingers[bufnr], linger_mod.make_pending_entry(src_path, src_line, source_text_hash, task))
end

--- Refresh a buffer's renders AND clear all linger state.
--- Used by manual refresh paths (:ObsidianTask refresh, <leader>tr).
--- Other rerender triggers (BufWritePost, FocusGained, reverse_index) keep
--- lingers intact via rerender_buffer.
---
--- @param bufnr     integer
--- @param workspace table?
function M.refresh_with_clear_lingers(bufnr, workspace)
  M._lingers[bufnr] = nil
  M._pending_lingers[bufnr] = nil
  -- Manual refresh is the user's explicit "discard plugin history" gesture —
  -- drop the per-dashboard undo/redo rings too.
  local ok, cmd = pcall(require, "obsidian-tasks.cmd")
  if ok and type(cmd.clear_dashboard_undo) == "function" then
    cmd.clear_dashboard_undo(bufnr)
  end
  M.rerender_buffer(bufnr, workspace)
end

--- Mark a windowless buffer for a deferred sync rerender on its next BufEnter.
---
--- Called by the reverse_index propagation paths (BufWritePost in autocmds.lua,
--- apply_source_edit in cmd/init.lua) INSTEAD of rerendering a windowless
--- buffer directly: a clear+render on a buffer with no window drifts its
--- stored cursor (line removals during clear carry it, and rerender_buffer's
--- cursor save/restore is a no-op because win_findbuf finds nothing).  We
--- defer to the buffer's next BufEnter, when it has a window and the cursor
--- can be preserved.
---
--- Idempotent — only one BufEnter autocmd is registered per buffer even if
--- several source writes land before the user switches to it.
---
--- @param bufnr integer
function M.mark_dirty_for_deferred_sync(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if vim.b[bufnr].obsidian_tasks_sync_dirty then
    return -- a BufEnter autocmd is already pending for this buffer
  end
  vim.b[bufnr].obsidian_tasks_sync_dirty = true
  vim.api.nvim_create_autocmd("BufEnter", {
    buffer = bufnr,
    once = true,
    desc = "obsidian-tasks: deferred dashboard sync after off-screen source edit",
    callback = function()
      vim.b[bufnr].obsidian_tasks_sync_dirty = nil
      if not vim.api.nvim_buf_is_valid(bufnr) then
        return
      end
      -- The current window now shows this buffer, so rerender_buffer can save
      -- and restore the cursor itself.  Its restore follows the TASK identity
      -- under the cursor, which is exactly what this deferred sync needs: the
      -- off-screen source edit can reorder the rendered lines.  Do NOT add an
      -- outer restore here — a row-pinned restore after the rerender would
      -- override the identity follow and put the cursor back on whatever task
      -- now occupies the old row.
      local path = vim.api.nvim_buf_get_name(bufnr)
      local ws
      pcall(function()
        ws = require("obsidian-tasks.util.obsidian").workspace_for_path(path)
      end)
      M.rerender_buffer(bufnr, ws)
    end,
  })
end

--- Mark *bufnr* for a deferred rerender on its next InsertLeave.
---
--- Called by rerender_buffer's insert-mode gate INSTEAD of clearing+rendering
--- while the user is typing: a rerender redraws from the index, which doesn't
--- yet contain the in-flight insert-mode lines (edit.flush drains them to
--- source only at InsertLeave), so rendering mid-insert would wipe the user's
--- typing.
---
--- The one-shot autocmd is buffer-local and registered AFTER the global
--- InsertLeave autocmd (created at setup time; autocmds for one event fire in
--- definition order), so it runs after flush/force_revert have drained the
--- queued edits — the rerender draws from an index that already includes them.
---
--- Idempotent — only one InsertLeave autocmd is registered per buffer even if
--- several rerender triggers fire during one insert session.
---
--- @param bufnr integer
function M._defer_rerender_to_insert_leave(bufnr)
  if vim.b[bufnr].obsidian_tasks_insert_rerender then
    return -- an InsertLeave autocmd is already pending for this buffer
  end
  vim.b[bufnr].obsidian_tasks_insert_rerender = true
  vim.api.nvim_create_autocmd("InsertLeave", {
    buffer = bufnr,
    once = true,
    desc = "obsidian-tasks: deferred rerender after focus/save during insert",
    callback = function()
      vim.b[bufnr].obsidian_tasks_insert_rerender = nil
      if not vim.api.nvim_buf_is_valid(bufnr) then
        return
      end
      local path = vim.api.nvim_buf_get_name(bufnr)
      local ws
      pcall(function()
        ws = require("obsidian-tasks.util.obsidian").workspace_for_path(path)
      end)
      M.rerender_buffer(bufnr, ws)
    end,
  })
end

-- ── Per-buffer orchestrator state ─────────────────────────────────────────────
--
--   M._buffer_state[bufnr] = {
--     {
--       block_range       = { fence_start, fence_end },  -- 1-indexed source/cleared positions
--       fence_first       = integer,    -- 0-indexed rendered fence row at last render time (stale after edits)
--       managed_fence_id  = integer|nil, -- managed-NS extmark ID for the opening fence (live-tracked)
--       render_range      = { first, last } | nil,  -- 0-indexed inserted task lines (stale after edits)
--       extmark_ids       = { eid, ... },            -- task extmark IDs (draw NS)
--       line_map          = { [lnum] = {src_path, src_line, src_hash, rendered_text, group_name, group_index, linger?, dim?} },
--       group_by, sort_by = the block's directives,
--       group_segments    = { [group_name] = { seg1, seg2, … } },
--       group_parts       = { [group_name] = { parts1, parts2, … } },
--       filters           = the query's filter nodes,
--       tree              = boolean (`show tree`),
--     },
--     ...
--   }
--
M._buffer_state = {}

--- Group name → per-key segment list for one query result (empty when the
--- block failed to run).  See query/run.lua step 6.
--- @param result table|nil  query_run.run result
--- @return table<string, string[]>
local function group_segments_of(result)
  local out = {}
  for _, g in ipairs((result and result.groups) or {}) do
    out[g.name] = g.segments
  end
  return out
end

--- Group name → per-key parts list (one list per key; a heading path key has
--- one part per heading).  See query/group.lua resolve_detailed.
--- @param result table|nil  query_run.run result
--- @return table<string, string[][]>
local function group_parts_of(result)
  local out = {}
  for _, g in ipairs((result and result.groups) or {}) do
    out[g.name] = g.parts
  end
  return out
end

-- ── Linger state ─────────────────────────────────────────────────────────────
-- _pending_lingers[bufnr]:  recently-mutated tasks awaiting linger promotion
--                           on the next rerender.  Status-change commands
--                           (toggle/done/cancel/onHold/inProgress) and the
--                           direct status-edit revert path push here via
--                           M._record_pending_linger().  Consumed by the
--                           next render_buffer call.
-- _lingers[bufnr]:          promoted lingers currently displayed in the
--                           buffer.  Survive BufWritePost/FocusGained/
--                           reverse_index re-renders; cleared by manual
--                           refresh, buffer reload, or task re-entering
--                           the live filter set.
--
-- These tables are the STATE; the decision LOGIC (entry shapes, promotion,
-- keep/drop, tree-subtree rebuild, lifecycle) lives in render/linger.lua —
-- see its header for the full entry-shape documentation.  Lingers are
-- displayed only in their pre-exit block; one entry per (block, group)
-- appearance.
M._pending_lingers = {}
M._lingers = {}

-- ── Per-block query AST cache ─────────────────────────────────────────────────
-- _query_cache[bufnr][block_index] = { query_text, ast, day }
--
-- Rebuilt by every render_buffer pass: a block whose query text is unchanged
-- since the previous render reuses the cached AST instead of re-running
-- query_parse.parse (FocusGained / cross-buffer propagation / post-toggle
-- rerenders all hit this).  query_run.run still executes every render — only
-- the PARSE is cached.  Correctness is guarded by exact query_text equality,
-- so block reordering or edits can never serve a stale AST.  `day` is the
-- os.date('%Y-%m-%d') the AST was parsed on: parse resolves relative dates
-- ('today', 'tomorrow', ...) to concrete ISO strings, so a day change is a
-- cache miss — otherwise a dashboard left open across midnight would serve
-- yesterday's resolution.  A failed parse is never cached (entry only
-- written when an AST was produced), so fixing broken query text always
-- reparses.
--
-- Deliberately NOT cleared by clear_buffer (which runs inside every render —
-- clearing there would defeat the cache).  Lifecycle boundaries that drop it:
-- clear_state (BufReadPre reload) and the BufDelete autocmd in autocmds.lua.
M._query_cache = {}

-- ── Diagnostic namespace ──────────────────────────────────────────────────────
-- Every render flushes invalid-field diagnostic entries (built by draw from
-- the layout's invalid_ranges metadata) under this namespace.  vim.diagnostic.
-- set replaces the namespace's entries for the buffer, so a single set call
-- per render handles both "add new" and "clear old".  clear_buffer +
-- BufDelete reset the namespace to drop diagnostics when the render goes
-- away.
M._diag_ns = vim.api.nvim_create_namespace("obsidian_tasks_diagnostics")

-- ── Source-row diagnostic namespace ───────────────────────────────────────────
-- Separate namespace for diagnostics on source-file task lines (every .md in
-- a workspace).  Kept distinct from the dashboard rendered-region namespace
-- (M._diag_ns) so a same-buffer dashboard can carry both kinds without one
-- clobbering the other via vim.diagnostic.set.
M._source_diag_ns = vim.api.nvim_create_namespace("obsidian_tasks_source_diagnostics")

--- Rebuild source-row diagnostics for *bufnr* from the in-memory index entry
--- for *file_path*.  Each task whose _invalid_ranges is populated emits one
--- diagnostic at its source row with byte-accurate col/end_col in raw_line
--- coordinates and the parser's error message.  vim.diagnostic.set replaces
--- the namespace's entries for the buffer; an empty list therefore clears.
---
--- @param bufnr     integer
--- @param file_path string  absolute path; uses the index's entry for it
function M.refresh_source_diagnostics(bufnr, file_path)
  if not vim.api.nvim_buf_is_valid(bufnr) or not file_path or file_path == "" then
    return
  end
  local diags = {}
  local idx = require("obsidian-tasks.index")
  local raw = type(idx._raw) == "function" and idx._raw() or {}
  -- Index keys are canonical (forward-slash); buffer-derived file_path is
  -- all-backslash on Windows, so normalize before the raw lookup.
  local entry = raw[require("obsidian-tasks.util.obsidian").normalize(file_path)]
  if entry and entry.tasks then
    for _, item in ipairs(entry.tasks) do
      local task = item.task
      local line_num = item.line_num or task._src_line
      if task and line_num and task._invalid_ranges then
        for field_key, range in pairs(task._invalid_ranges) do
          local message = (task._errors and task._errors[field_key]) or "invalid field value"
          diags[#diags + 1] = {
            lnum = line_num - 1, -- index uses 1-indexed lines; diagnostics 0-indexed
            col = math.max(0, range[1] - 1),
            end_lnum = line_num - 1,
            end_col = math.max(0, range[2] - 1),
            message = message,
            severity = vim.diagnostic.severity.WARN,
            source = "obsidian-tasks",
          }
        end
      end
    end
  end
  pcall(vim.diagnostic.set, M._source_diag_ns, bufnr, diags)
end

-- ── Lazy-init guard ───────────────────────────────────────────────────────────
-- Tracks workspaces for which a refresh_all walk has already been kicked off.
-- Prevents re-triggering the walk on each recursive render call when the vault
-- has zero tasks (which would produce an infinite loop).
-- Keyed by workspace.root string — ad-hoc workspaces are freshly-built tables
-- each lookup, so object identity would never match.
local _lazy_init_started = {}

--- Clear the lazy-init guard (for testing).
---
--- The guard is a session-lifetime table, so a test that must exercise the
--- FIRST-render walk has to drop it — clearing the index alone is not enough.
--- Without this, such a test passes only when it runs before any other test
--- renders a dashboard in the same workspace, which makes it order-dependent.
--- @return nil
function M._reset_lazy_init()
  _lazy_init_started = {}
end

-- ── Opening-fence pattern ─────────────────────────────────────────────────────

--- Match the opening fence of a tasks block.
--- @param line string
--- @return boolean
local function is_open_fence(line)
  -- Match exactly ```tasks (with optional leading whitespace).
  return line:match("^%s*```tasks%s*$") ~= nil
end

--- Match a generic closing fence (``` only, not ```tasks).
--- @param line string
--- @return boolean
local function is_close_fence(line)
  return line:match("^%s*```%s*$") ~= nil
end

-- ── Public API ────────────────────────────────────────────────────────────────

--- Return true if *bufnr* contains at least one ```tasks block.
--- Single-pass early-exit scan.
---
--- @param bufnr integer
--- @param lines string[]?  buffer lines, fetched when omitted (callers that
---   already hold a full nvim_buf_get_lines snapshot pass it to avoid a
---   second fetch — see render_buffer)
--- @return boolean
function M.has_tasks_block(bufnr, lines)
  lines = lines or vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for _, line in ipairs(lines) do
    if is_open_fence(line) then
      return true
    end
  end
  return false
end

--- Return the list of ```tasks blocks in *bufnr*.
--- Each entry: { fence_start, query_start, query_end, fence_end }  (1-indexed).
--- An empty query (opening fence immediately followed by closing fence) has
--- query_start > query_end.
---
--- @param bufnr integer
--- @param lines string[]?  buffer lines, fetched when omitted (see
---   has_tasks_block)
--- @return table[]
function M.find_blocks(bufnr, lines)
  lines = lines or vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local blocks = {}
  local open_at = nil -- 1-indexed line number of the current opening fence

  for i, line in ipairs(lines) do
    if open_at == nil then
      if is_open_fence(line) then
        open_at = i
      end
    else
      if is_close_fence(line) then
        blocks[#blocks + 1] = {
          fence_start = open_at,
          query_start = open_at + 1,
          query_end = i - 1,
          fence_end = i,
        }
        open_at = nil
      end
    end
  end

  return blocks
end

--- Render all ```tasks blocks in *bufnr*.
---
--- Pipeline per block:
---   buffer text → query/parse → query/run (index) → render/layout → render/draw
---
--- If the index is empty when the first render runs, an async vault walk is
--- kicked off and render is retried once the walk completes (non-blocking).
---
--- After rendering, applies manual folds for each block.
---
--- @param bufnr     integer
--- @param workspace table?  workspace object (required for lazy index init)
function M.render_buffer(bufnr, workspace)
  local draw = require("obsidian-tasks.render.draw")
  local layout_mod = require("obsidian-tasks.render.layout")
  local query_parse = require("obsidian-tasks.query.parse")
  local query_run = require("obsidian-tasks.query.run")
  local index = require("obsidian-tasks.index")
  local folds_mod = require("obsidian-tasks.render.folds")
  local status_mod = require("obsidian-tasks.task.status")
  local revert = require("obsidian-tasks.render.revert")
  local hygiene = require("obsidian-tasks.render.hygiene")

  -- ── 0. Guard: buffer must still be valid ───────────────────────────────────
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end

  -- ── 1. Check for tasks blocks ──────────────────────────────────────────────
  if not M.has_tasks_block(bufnr) then
    return
  end

  -- Plugin mutations are not user edits — suppress eventignore signals, keep
  -- them out of undo, and (if clean_baseline allows) clear `modified` after.
  hygiene.with_clean_buffer(bufnr, function()
    -- Suppress on_lines callbacks for the duration of this render so our own
    -- buffer mutations don't trigger spurious reverts.  Placed after the cheap
    -- guard checks so we only touch the suppress counter when we will actually
    -- mutate the buffer.
    --
    -- with_suppressed guarantees unsuppress() even if an unexpected exception
    -- escapes the render pipeline (e.g. from draw or folds); the outer pcall
    -- downgrades that exception to a warn below.
    local _render_ok, _render_err = pcall(revert.with_suppressed, bufnr, function()
      -- ── 2. Lazy index init ─────────────────────────────────────────────────────
      -- Per-workspace: kick off a full vault walk on the first dashboard
      -- render so the index is complete before queries run.
      --
      -- This used to additionally gate on `index.tasks_in(...)() == nil`
      -- (skip the walk if any tasks were already indexed), but that broke
      -- once BufReadPost started populating per-file index entries for
      -- source-row diagnostics: the dashboard would observe a partial index
      -- (only files the user had opened) and skip the full walk, producing
      -- results that depended on which buffers were opened first.
      --
      -- refresh_all runs a full vault walk via scan.walk_files: it discovers
      -- task-bearing files with ripgrep and full-reads each (one disk read per
      -- file feeding both the ignore check and the node parse).  It does NOT
      -- route through the mtime-gated refresh_file, so an already-indexed file
      -- IS re-read on every refresh_all — the cost of always firing it is the
      -- ripgrep walk plus a re-read of each discovered file.  We gate on
      -- _lazy_init_started so this only happens once per workspace per session.
      do
        local ws_key = workspace and tostring(workspace.root)
        if ws_key and not _lazy_init_started[ws_key] then
          _lazy_init_started[ws_key] = true
          index.refresh_all(workspace, function()
            vim.schedule(function()
              -- rerender_buffer, NOT render_buffer: the walk completes at an
              -- arbitrary later moment, possibly while the user is typing in
              -- this buffer.  rerender_buffer's insert-mode gate defers to
              -- InsertLeave (an ungated render here wiped in-flight typing),
              -- and it preserves cursor + fold state across the refresh.
              M.rerender_buffer(bufnr, workspace)
            end)
          end)
        end
      end

      -- ── 3. Capture pre-clear state + clear previous render ─────────────────
      -- pre_clear_state lets the linger-decision step below find which block(s)
      -- a now-exited task previously appeared in.  Capture BEFORE clear_buffer
      -- since clear_buffer wipes M._buffer_state[bufnr].
      local pre_clear_state = M._buffer_state[bufnr]
      M.clear_buffer(bufnr)

      -- ── 4. Find all blocks (positions in now-cleared buffer) ───────────────────
      -- Single post-clear line fetch: find_blocks AND the per-block query-text
      -- slicing in pass 1 both read from this snapshot.  Safe because pass 1
      -- performs no buffer mutations (first mutation is draw.draw in pass 2).
      -- The has_tasks_block guard above necessarily ran on the PRE-clear
      -- buffer (it decides whether to clear at all), so its fetch can't be
      -- reused here — clear_buffer just removed the rendered task lines.
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local blocks = M.find_blocks(bufnr, lines)
      if #blocks == 0 then
        -- No complete (paired) blocks found (e.g. unclosed fence); bail out.
        -- unsuppress() is called by the pcall wrapper below.
        return
      end

      -- ── 5a. Pass 1: parse + run each block ─────────────────────────────────
      -- Collect ASTs and query results before any layout/draw so the linger
      -- decision (5b) can compute the buffer-wide live set.  No buffer
      -- mutations in this pass, so positions don't need offset adjustment.
      local per_block = {}
      local prev_query_cache = M._query_cache[bufnr] or {}
      local new_query_cache = {}
      -- Resolution day for relative-date filters: query_parse.parse resolves
      -- 'today'/'tomorrow'/'next monday'/... to concrete ISO strings at parse
      -- time, so a cached AST freezes them.  Stamp entries with the day they
      -- were parsed and treat a day change as a cache miss — a dashboard left
      -- open across midnight reparses on the next render instead of serving
      -- yesterday's resolution.
      local today = os.date("%Y-%m-%d")
      for bi, block in ipairs(blocks) do
        local fence_first0 = block.fence_start - 1
        local fence_last0 = block.fence_end - 1

        local query_text = ""
        if block.query_start <= block.query_end then
          query_text = table.concat(lines, "\n", block.query_start, block.query_end)
        end

        -- AST cache hit: same block slot, identical query text, same resolution
        -- day → skip parse.  query_run.run still executes (index contents
        -- change between renders).
        local cached = prev_query_cache[bi]
        local cached_ast = (cached and cached.query_text == query_text and cached.day == today) and cached.ast or nil

        local ast, result
        local ok, err = pcall(function()
          ast = cached_ast or query_parse.parse(query_text)
          local ws_root = workspace and workspace.root or nil
          result = query_run.run(ast, index, ws_root)
        end)

        -- Cache only when an AST was produced.  A thrown parse leaves `ast`
        -- nil → no entry → a later fix of the query text (or even the same
        -- text) reparses instead of replaying a cached failure.  A run()
        -- failure after a successful parse still caches: the AST is valid.
        if ast ~= nil then
          new_query_cache[bi] = { query_text = query_text, ast = ast, day = today }
        end

        per_block[#per_block + 1] = {
          block = block,
          fence_first0 = fence_first0,
          fence_last0 = fence_last0,
          ast = ok and ast or nil,
          result = ok and result or nil,
          parse_ok = ok,
          parse_err = err,
        }
      end
      -- Replace wholesale so entries for removed/renumbered blocks drop out.
      M._query_cache[bufnr] = new_query_cache

      -- ── 5b. Linger decision ────────────────────────────────────────────────
      -- Delegated to render/linger.lua (entry shapes + lifecycle documented
      -- there).  Uses live tasks from per_block results and pre_clear_state's
      -- line_map to promote / drop pending entries and existing lingers, and
      -- rebuilds kept tree lingers from the current node model.  Operates as
      -- a no-op when linger_on_filter_exit = false (pending is always empty
      -- and any leftover _lingers is dropped naturally).  State stays HERE:
      -- decide() is pure-ish logic; only this module writes M._lingers /
      -- M._pending_lingers.
      local linger_mod = require("obsidian-tasks.render.linger")
      local new_lingers, lingers_by_block = linger_mod.decide({
        per_block = per_block,
        pre_clear_state = pre_clear_state,
        pending = M._pending_lingers[bufnr] or {},
        existing = M._lingers[bufnr] or {},
        linger_enabled = (M._opts and M._opts.linger_on_filter_exit ~= false) and true or false,
      })

      M._lingers[bufnr] = #new_lingers > 0 and new_lingers or nil
      M._pending_lingers[bufnr] = nil

      -- ── 5c. Pass 2: layout + draw each block ───────────────────────────────
      local new_buf_state = {}
      -- `offset` tracks cumulative task lines inserted by prior blocks so we can
      -- adjust fence positions for subsequent blocks.
      local offset = 0
      -- Accumulate fold descriptors { fence_first, fence_last } for post-render fold pass.
      -- Folds cover ONLY the fence lines; rendered task lines stay visible below.
      local fold_blocks = {}
      -- Per-buffer subtree fold-text info, keyed by the 1-indexed first-child row
      -- (child_fold_range start == v:foldstart for a closed subtree fold).  Each
      -- value { items, tasks_total, tasks_done, indent } is computed below over a
      -- subtree's HIDDEN descendant rows and handed to folds.apply_folds so
      -- folds.foldtext can render "{indent}▸ T items · N/M done" without parsing
      -- line text.  Rebuilt every render (folds.set_foldinfo replaces it wholesale).
      local fold_info = {}
      -- Aggregate diagnostic entries from every block; flushed via
      -- vim.diagnostic.set once after the loop so users see one coherent
      -- diagnostic set per render (no per-block flicker).
      local all_diagnostics = {}

      -- Alias resolver for the [[basename|alias]] backlink suffix.  Notes
      -- without a frontmatter alias render a plain [[basename]] (see layout).
      local resolve_alias = require("obsidian-tasks.render.alias").for_path

      for i, pb in ipairs(per_block) do
        local block = pb.block
        -- 0-indexed positions adjusted by cumulative insertions from prior blocks.
        local fence_first = pb.fence_first0 + offset
        local fence_last = pb.fence_last0 + offset
        local fence_range = { fence_first, fence_last }

        -- Build layout lines (with this block's filtered lingers).
        local layout_lines
        if pb.parse_ok then
          local ok2, err2 = pcall(function()
            layout_lines = layout_mod.layout(pb.result, {
              lingers = lingers_by_block[i] or {},
              group_by = (pb.ast and pb.ast.group_by) or {},
              dim_completed = M._opts and M._opts.dim_completed_tasks ~= false,
              resolve_alias = resolve_alias,
            })
          end)
          if not ok2 then
            pb.parse_ok = false
            pb.parse_err = err2
          end
        end
        if not pb.parse_ok then
          local msg = type(pb.parse_err) == "string" and pb.parse_err or tostring(pb.parse_err)
          layout_lines = {
            {
              kind = "error",
              text = "▼ INTERNAL ERROR: " .. msg,
              src_path = nil,
              src_line = nil,
              src_hash = nil,
              indent = "",
            },
            {
              kind = "footer",
              text = "─",
              src_path = nil,
              src_line = nil,
              src_hash = nil,
              indent = "",
            },
          }
        end

        -- Draw the block.  Returns per-block diagnostic entries which we
        -- aggregate for a single vim.diagnostic.set call after the loop.
        local draw_result = draw.draw(bufnr, fence_range, layout_lines)
        if draw_result and draw_result.diagnostics then
          for _, d in ipairs(draw_result.diagnostics) do
            all_diagnostics[#all_diagnostics + 1] = d
          end
        end

        -- Count tasks inserted for the offset update.
        local n_tasks = 0
        for _, ll in ipairs(layout_lines) do
          if ll.kind == "task" then
            n_tasks = n_tasks + 1
          end
        end

        -- Build per-block orchestrator state from draw's recorded state.
        local block_state_map = draw.render_state(bufnr)
        local block_draw_state = block_state_map and block_state_map[fence_first]

        -- Build line_map: lnum (0-indexed) → src metadata.
        local line_map = {}
        -- Populate line_map from inserted_range + layout_lines task order.
        -- `rendered_text` is the canonical buffer line we just wrote; the
        -- revert/commit path compares it against the live row to detect status
        -- edits and reject any other modification.
        -- Per-subtree fold ranges (0-indexed buffer rows), built from the
        -- tree rows' fold_group tags.  Contiguous task records sharing one
        -- fold_group form one native manual fold nested inside the fence fold
        -- (Phase 4).  Empty in the flat (non-tree) path — no fold_group set.
        local subtree_fold_ranges = {}
        local fold_range_by_group = {} -- fold_group → { first, last } (0-indexed)
        if block_draw_state and block_draw_state.inserted_range then
          local insert_start = block_draw_state.inserted_range[1]
          local task_idx = 0
          for _, ll in ipairs(layout_lines) do
            if ll.kind == "task" then
              local lnum = insert_start + task_idx
              line_map[lnum] = {
                src_path = ll.src_path,
                src_line = ll.src_line,
                src_hash = ll.src_hash,
                rendered_text = ll.text,
                -- Status symbol (tree task rows) so the subtree fold-text count
                -- pass can classify a row as Done/Cancelled without parsing text.
                status_symbol = ll.status_symbol,
                linger = ll.linger or nil,
                dim = ll.dim or nil,
                -- Captured at layout time so promotion can recover the prior
                -- group/position when this task is later lingered.
                group_name = ll.group_name,
                group_index = ll.group_index,
                -- Tree metadata (nil in the flat path).
                fold_group = ll.fold_group,
                tree_kind = ll.tree_kind,
                read_only = ll.read_only or nil,
                -- Whether this row was a LIT MATCHED root (tree mode).  Used by
                -- the linger promotion gate: in a `show tree` block, only a
                -- matched ROOT lingers as a subtree block when it leaves the
                -- filter — a dragged DESCENDANT (matched=false) never left the
                -- FILTER (it was pulled in by subtree-drag), so it must NOT
                -- linger.  nil/false on flat rows and tree descendants.
                matched = ll.matched or nil,
              }
              -- fold_group 0 is the DIM connector-ancestor sentinel ("always
              -- visible, not foldable"): it must NOT join any subtree fold, so
              -- folding a matched subtree never hides the breadcrumb above it.
              if ll.fold_group ~= nil and ll.fold_group ~= 0 then
                local fr = fold_range_by_group[ll.fold_group]
                if not fr then
                  fold_range_by_group[ll.fold_group] = { lnum, lnum, order = #subtree_fold_ranges + 1 }
                  subtree_fold_ranges[#subtree_fold_ranges + 1] = fold_range_by_group[ll.fold_group]
                else
                  fr[2] = lnum
                end
              end
              task_idx = task_idx + 1
            end
          end
        end

        -- Collect task extmark IDs.
        local extmark_ids = {}
        if block_draw_state and block_draw_state.em_map then
          for eid in pairs(block_draw_state.em_map) do
            extmark_ids[#extmark_ids + 1] = eid
          end
        end

        -- Fold range covers only the fence lines so rendered tasks remain visible
        -- below the collapsed query (AC1).  For a TREE block we additionally pass
        -- the per-subtree fold ranges so folds.apply_folds nests one manual fold
        -- per fold_group inside this block (default EXPANDED — see folds.lua).
        -- Normalize order-keyed range tables to plain {first,last} pairs.
        local clean_subtree_folds = {}
        for _, fr in ipairs(subtree_fold_ranges) do
          clean_subtree_folds[#clean_subtree_folds + 1] = { fr[1], fr[2] }
        end

        -- Compute per-subtree fold-text counts over each fold's HIDDEN DESCENDANT
        -- rows (root+1 .. last).  Only subtrees with >=2 descendant rows actually
        -- fold (child_fold_range returns nil otherwise), so skip the rest.  Counts
        -- are stashed in `fold_info` keyed by the 1-indexed first-child row
        -- (child_fold_range's start), which equals v:foldstart for the closed fold.
        --   items (T)       = every non-blank hidden row (lit, dim, context,
        --                     bullet, connector sentinel) — pure rows-collapsed.
        --   tasks_total (M) = hidden LIT task rows (tree_kind=="task", not dim);
        --                     bullets / dim-context tasks excluded.
        --   tasks_done (N)  = those M whose status is Done or Cancelled.
        --   indent          = leading whitespace of the first child row.
        for _, fr in ipairs(subtree_fold_ranges) do
          local root0, last0 = fr[1], fr[2]
          local fold_start_1 = folds_mod.child_fold_range(root0, last0)
          if fold_start_1 then
            local items, tasks_total, tasks_done = 0, 0, 0
            for lnum = root0 + 1, last0 do
              local meta = line_map[lnum]
              if meta and meta.tree_kind ~= "blank" then
                items = items + 1
                if meta.tree_kind == "task" and not meta.dim then
                  tasks_total = tasks_total + 1
                  if status_mod.is_completed(meta.status_symbol) then
                    tasks_done = tasks_done + 1
                  end
                end
              end
            end
            -- Leading whitespace of the first child row (visual nesting).
            local first_child = line_map[root0 + 1]
            local indent = ((first_child and first_child.rendered_text) or ""):match("^%s*") or ""
            fold_info[fold_start_1] = {
              items = items,
              tasks_total = tasks_total,
              tasks_done = tasks_done,
              indent = indent,
            }
          end
        end
        fold_blocks[#fold_blocks + 1] = {
          fence_first = fence_first,
          fence_last = fence_last,
          subtree_folds = clean_subtree_folds,
        }

        new_buf_state[#new_buf_state + 1] = {
          block_range = { block.fence_start, block.fence_end },
          fence_first = fence_first, -- 0-indexed rendered fence row (stale if user edits between renders)
          -- managed_fence_id is the managed-NS extmark that Neovim auto-tracks to
          -- the live fence position even after source-line insertions/deletions.
          managed_fence_id = block_draw_state and block_draw_state.managed_fence_id or nil,
          render_range = block_draw_state and block_draw_state.inserted_range or nil,
          extmark_ids = extmark_ids,
          line_map = line_map,
          group_by = (pb.ast and pb.ast.group_by) or {},
          sort_by = (pb.ast and pb.ast.sort_by) or {},
          -- Group-top write path (plan D3/D6, render/group_top_write.lua):
          -- group name → its per-key segments (a heading can contain " / ", so
          -- the joined name cannot be split back), the query's filters and
          -- its AST (the "this query hides it" check reruns the query, so a
          -- `limit` counts too), and the `show tree` flag.
          group_segments = group_segments_of(pb.result),
          group_parts = group_parts_of(pb.result),
          filters = (pb.ast and pb.ast.filters) or {},
          ast = pb.ast,
          tree = (pb.ast and pb.ast.tree) or false,
          -- Phase 4: per-subtree fold ranges (0-indexed buffer rows) for fold
          -- state capture/restore across re-render.  Empty for flat blocks.
          subtree_folds = clean_subtree_folds,
        }

        offset = offset + n_tasks
      end

      M._buffer_state[bufnr] = new_buf_state

      -- Flush aggregated invalid-field diagnostics for this buffer.  Calling
      -- vim.diagnostic.set with the full list replaces any previous entries
      -- in the namespace, so this also serves to clear diagnostics for fields
      -- that are no longer invalid (or no longer rendered).
      pcall(vim.diagnostic.set, M._diag_ns, bufnr, all_diagnostics)

      -- ── 6. Apply manual folds for all rendered blocks ──────────────────────────
      -- Each block's FENCE is folded (its query line collapses) while rendered
      -- tasks stay visible underneath (AC1).  For `show tree` blocks, one manual
      -- fold per subtree fold_group is also created, defaulting EXPANDED.
      -- setup_window() (foldmethod + foldcolumn + foldtext) is called inside
      -- apply_folds for each window.
      --
      -- When default_folded = false we still build the subtree folds (so the
      -- fold structure exists and za/zc work) but leave the fence fold OPEN.
      -- Detect whether any block carries subtree folds so a flat dashboard with
      -- default_folded=false keeps its old behavior (no apply_folds call).
      local has_subtree_folds = false
      for _, fb in ipairs(fold_blocks) do
        if fb.subtree_folds and #fb.subtree_folds > 0 then
          has_subtree_folds = true
          break
        end
      end
      if M._opts.default_folded ~= false then
        folds_mod.apply_folds(bufnr, fold_blocks, true, fold_info)
      elseif has_subtree_folds then
        folds_mod.apply_folds(bufnr, fold_blocks, false, fold_info)
      else
        -- No apply_folds call this render (flat dashboard, default_folded=false):
        -- still replace any stale subtree fold-text info so foldtext can't read a
        -- previous tree render's counts.
        folds_mod.set_foldinfo(bufnr, nil)
      end

      -- ── 7. Update reverse index ────────────────────────────────────────────────
      -- Collect the unique set of source paths referenced by this render so
      -- index.reverse_index(path) can return this buffer.
      local paths_set = {}
      for _, block_state in ipairs(new_buf_state) do
        for _, meta in pairs(block_state.line_map) do
          if meta.src_path then
            paths_set[meta.src_path] = true
          end
        end
      end
      index.set_render_paths(bufnr, paths_set)

      -- ── 8. Attach read-only revert listener (idempotent) ──────────────────────
      -- Must be called AFTER managed regions are established so the listener has
      -- valid region extmarks to check against.  Updates the stored workspace on
      -- subsequent calls so rerender_buffer always uses the current workspace.
      --
      -- Pass a closure over `M` (the real module table) as the render function.
      -- This ensures do_revert always calls the real implementation even when a
      -- test has replaced package.loaded["obsidian-tasks.render.init"] with a mock.
      -- render_buffer (not rerender_buffer) is used here: do_revert performs its
      -- own snapshot-based line removal before calling this function, so the
      -- fold-state-preserving rerender_buffer path is not needed.
      revert.attach(bufnr, workspace, function(b, w)
        M.render_buffer(b, w)
      end)
    end) -- end with_suppressed wrapper

    if not _render_ok then
      require("obsidian-tasks.log").warn("render_buffer error: " .. tostring(_render_err))
    end
  end) -- end with_clean_buffer

  -- After a successful (or partial) render the dashboard has no pending user
  -- edits we don't already know about: the only mutations were ours.
  hygiene.mark_clean(bufnr)
end

--- Refresh a buffer: clear all renders then re-render from scratch.
---
--- @param bufnr     integer
--- @param workspace table?
function M.refresh_buffer(bufnr, workspace)
  -- render_buffer does its own internal clear; an explicit clear here would
  -- wipe pre_clear_state needed for linger promotion.
  M.render_buffer(bufnr, workspace)
end

--- Capture the CLOSED subtree folds of *bufnr*, keyed by their matched root's
--- "src_path:src_line" (see rerender_buffer step 1b for why the LIVE root row is
--- probed).  Must run BEFORE the managed extmarks are cleared.  Also used by
--- revert.do_revert, so the canonical rerender after an insert keeps the
--- subtrees the user collapsed.
---
--- @param bufnr integer
--- @return table<string, true>
function M._capture_closed_subtrees(bufnr)
  local folds_mod = require("obsidian-tasks.render.folds")
  local closed_subtree_roots = {}
  local old_buf_state = M._buffer_state[bufnr]
  if old_buf_state then
    local managed_mod_1b = require("obsidian-tasks.render.managed")
    for _, block_state in ipairs(old_buf_state) do
      for _, sf in ipairs(block_state.subtree_folds or {}) do
        local meta = block_state.line_map and block_state.line_map[sf[1]]
        if meta and meta.src_path and meta.src_line then
          -- Live 0-indexed row of the root task (auto-tracked by Neovim),
          -- falling back to the stale sf[1] when no live extmark is found
          -- (e.g. unit tests with a mock draw module / no real extmarks).
          --
          -- D2: a matched root can render multiple times (LIT fold-owner in the
          -- groups it matches; DIM breadcrumb copies where only a relative
          -- matched).  The children fold is owned by the LIT instance, so resolve
          -- to the fold-owning (fold_group ~= 0) copy nearest this fold's prior
          -- root row sf[1] — NOT just any (src_path, src_line) match, which could
          -- land on a dim breadcrumb whose row+1 is not the fold's first child.
          local live_root_row = managed_mod_1b.live_fold_root_row_for_source(
            bufnr,
            meta.src_path,
            meta.src_line - 1,
            sf[1]
          ) or sf[1]
          -- Subtree folds are CHILDREN-ONLY ([root+1..last]); the root row itself
          -- is never folded.  Probe the first child row (live_root_row + 1) to read
          -- whether the user collapsed this subtree.
          local state = folds_mod.capture_fold_state(bufnr, live_root_row + 1)
          if state == "closed" then
            closed_subtree_roots[meta.src_path .. ":" .. tostring(meta.src_line)] = true
          end
        end
      end
    end
  end

  return closed_subtree_roots
end

--- Re-close the subtree folds whose root key is in *closed_subtree_roots*
--- (from M._capture_closed_subtrees) after a render rebuilt every fold open.
---
--- @param bufnr                integer
--- @param closed_subtree_roots table<string, true>
function M._reclose_subtrees(bufnr, closed_subtree_roots)
  local folds_mod = require("obsidian-tasks.render.folds")
  if next(closed_subtree_roots) ~= nil then
    local new_buf_state = M._buffer_state[bufnr]
    if new_buf_state then
      for _, block_state in ipairs(new_buf_state) do
        for _, sf in ipairs(block_state.subtree_folds or {}) do
          local root_row = sf[1]
          local meta = block_state.line_map and block_state.line_map[root_row]
          if meta and meta.src_path and meta.src_line then
            local key = meta.src_path .. ":" .. tostring(meta.src_line)
            if closed_subtree_roots[key] then
              -- Re-close the CHILDREN-ONLY range ([root+1..last]); skip subtrees
              -- too small to fold (child_fold_range returns nil).
              local s1, e1 = folds_mod.child_fold_range(sf[1], sf[2])
              if s1 then
                folds_mod.close_fold_range(bufnr, s1, e1)
              end
            end
          end
        end
      end
    end
  end
end

--- Re-render a buffer while preserving block fold states.
---
--- Used by BufWritePost and FocusGained handlers so that:
---   • Existing blocks retain their open/closed state after re-render.
---   • New blocks (not present in prior render) are folded per default_folded.
---   • Deleted blocks (rendered lines removed by clear) are cleaned up.
---
--- Algorithm:
---   1. Before clearing: snapshot the source-fence-row → fold-state map from
---      the current _buffer_state (compensating for rendered lines so rows match
---      the cleared buffer).
---   2. Clear and re-render (render_buffer applies folds for all blocks when
---      default_folded=true, or leaves them open when default_folded=false).
---   3. For blocks whose old fold state was "open" AND render_buffer applied
---      folds (default_folded=true), re-open those folds.
---
--- @param bufnr     integer
--- @param workspace table?
function M.rerender_buffer(bufnr, workspace)
  -- Execution-time insert-mode gate (same pattern as edit.flush / revert.
  -- do_revert): FocusGained and reverse-index rerenders can fire while the
  -- user is typing in this buffer (terminal refocus, autosave timers).  A
  -- clear+render here redraws from the index, which doesn't yet contain the
  -- in-flight insert-mode lines (flush drains at InsertLeave), so it would
  -- wipe the user's typing.  Defer to InsertLeave instead.
  if bufnr == vim.api.nvim_get_current_buf() and require("obsidian-tasks.render.hygiene").in_insert_mode() then
    M._defer_rerender_to_insert_leave(bufnr)
    return
  end

  local folds_mod = require("obsidian-tasks.render.folds")
  local managed_mod = require("obsidian-tasks.render.managed")

  -- ── 0. Snapshot cursor positions for every window showing this buffer ─────
  -- The snapshot records the TASK under each cursor — its (src_path, src_line)
  -- identity from the live extmark — plus the screen row it sits on.  Step 4
  -- puts the cursor back on that same task even when the render reorders the
  -- lines, so user-triggered rerenders (`<leader>tr`, `<leader>tT`, auto-refresh
  -- on save/focus) no longer land the cursor on a different task.  A cursor that
  -- is not on a rendered task row falls back to the old row/column clamp.
  -- See render/cursor.lua for the identity key and the ranking rules.
  local cursor_mod = require("obsidian-tasks.render.cursor")
  local cursor_snapshot = cursor_mod.save(bufnr)

  -- ── 1. Snapshot fold states keyed by post-clear source-fence-row ──────────
  -- We use LIVE extmark positions for both fences and task regions, so fold
  -- states remain correct even when source lines have been inserted or deleted
  -- above existing rendered blocks between renders.
  --
  -- Algorithm:
  --   a) Get all live task-region positions via managed.all_regions() — these
  --      are the rows that clear_buffer will remove.
  --   b) For each old block, query its managed_fence_id extmark for the LIVE
  --      fence row (auto-tracked by Neovim despite intervening edits).
  --   c) source_fence_start = live_fence_row − (task lines at rows < live_fence) + 1
  --      This equals the 1-indexed position find_blocks() returns after clear.
  --   d) Sort blocks by live fence row so that when two blocks map to the same
  --      source position (e.g. a deleted block's extmark collapsed onto a
  --      surviving block's fence), the surviving block (higher live row) wins.
  local fold_states = {} -- source_fence_start (1-indexed, post-clear) → "open"|"closed"

  local old_buf_state = M._buffer_state[bufnr]
  if old_buf_state then
    local ns = managed_mod.namespace()

    -- Live task-region positions, sorted ascending by start_row.
    local live_regions = managed_mod.all_regions(bufnr)

    -- Pair each old block with its live fence row (from extmark) or stale fallback.
    local fence_entries = {}
    for _, block_state in ipairs(old_buf_state) do
      local live_fence_row = nil
      local mfid = block_state.managed_fence_id
      if mfid then
        local pos = vim.api.nvim_buf_get_extmark_by_id(bufnr, ns, mfid, {})
        if pos and pos[1] then
          live_fence_row = pos[1] -- 0-indexed
        end
      end
      -- Fall back to the stale fence_first when managed extmark is unavailable
      -- (e.g. in unit tests that use a mock draw module without real extmarks).
      if live_fence_row == nil then
        live_fence_row = block_state.fence_first
      end
      fence_entries[#fence_entries + 1] = { fence_row = live_fence_row, block_state = block_state }
    end

    -- Sort ascending so higher-row blocks overwrite lower-row blocks when they
    -- share the same computed source position (surviving block wins over deleted).
    table.sort(fence_entries, function(a, b)
      return a.fence_row < b.fence_row
    end)

    for _, entry in ipairs(fence_entries) do
      local live_fence_row = entry.fence_row

      -- Count rendered task lines at rows strictly before this fence.
      -- They will be removed by clear_buffer and must not be counted in
      -- the source (post-clear) position.
      local task_lines_before = 0
      for _, region in ipairs(live_regions) do
        if region[1] < live_fence_row then
          task_lines_before = task_lines_before + (region[2] - region[1] + 1)
        end
      end

      -- 1-indexed source position = what find_blocks() will return after clear.
      local source_fence_start = live_fence_row - task_lines_before + 1

      -- Capture at the LIVE fence row (not the stale fence_first stored in state).
      fold_states[source_fence_start] = folds_mod.capture_fold_state(bufnr, live_fence_row)
    end
  end

  -- ── 1b. Snapshot CLOSED subtree folds keyed by their matched root ──────────
  -- Subtree folds default open; to preserve a user-closed subtree across a
  -- re-render, capture the set of closed-subtree root keys (src_path:src_line)
  -- before clearing.  After render we re-close any subtree whose root row maps
  -- to a captured key.  Keying on the source line (not buffer row) keeps the
  -- match stable across the clear+reinsert and across source edits above.
  --
  -- CRITICAL: capture the fold state at the LIVE root row, not the stored
  -- sf[1].  sf[1] is the 0-indexed root row at the PRIOR render; on a
  -- BufWritePost / FocusGained / deferred-sync re-render a source insert/delete
  -- above the block shifts the live rendered rows, so capture_fold_state(sf[1])
  -- would read the wrong line and a user-CLOSED subtree would be mis-captured
  -- as open and re-open.  We use line_map[sf[1]] (prior-render-consistent with
  -- sf[1]) only to identify WHICH task is the root, then re-derive that task's
  -- CURRENT rendered row from its stable (src_path, src_line) via the live
  -- per-task extmark — mirroring how the fence capture above uses managed
  -- extmark positions.
  local closed_subtree_roots = M._capture_closed_subtrees(bufnr)

  -- ── 2. Re-render ───────────────────────────────────────────────────────────
  -- render_buffer does its own internal clear_buffer and applies folds for ALL
  -- blocks if default_folded=true, or leaves them open if default_folded=false.
  -- Calling clear_buffer here too would wipe M._buffer_state[bufnr] before
  -- render_buffer can capture it as pre_clear_state for linger promotion.
  M.render_buffer(bufnr, workspace)

  -- ── 2b. Re-close preserved subtree folds ───────────────────────────────────
  -- render_buffer recreated every subtree fold OPEN.  Re-close the ones the user
  -- had collapsed before, matched by their root's (src_path, src_line).
  M._reclose_subtrees(bufnr, closed_subtree_roots)

  -- ── 3. Restore "open" fold states when default_folded=true ─────────────────
  -- When default_folded=false, render_buffer leaves folds open — nothing to do.
  -- When default_folded=true, render_buffer closes all folds; we re-open the
  -- blocks that were open before.
  if M._opts.default_folded ~= false then
    local new_buf_state = M._buffer_state[bufnr]
    if new_buf_state then
      for _, new_block_state in ipairs(new_buf_state) do
        local source_fence_start = new_block_state.block_range[1] -- 1-indexed (cleared buffer)
        local old_state = fold_states[source_fence_start]
        if old_state == "open" then
          -- Block existed before and was open; re-open it.
          -- fence_first is 0-indexed; :foldopen takes 1-indexed.
          folds_mod.open_fold(bufnr, new_block_state.fence_first + 1)
        end
        -- old_state == "closed" → already closed by apply_folds (no action)
        -- old_state == nil      → new block; apply_folds already closed it (default_folded)
      end
    end
  end

  -- ── 4. Restore cursor positions ───────────────────────────────────────────
  -- Must run AFTER render_buffer has rebuilt M._buffer_state[bufnr]: the
  -- restore ranks the candidate rows out of the NEW line_maps, so restoring
  -- earlier would silently degrade to the row/column clamp.  The clamp is still
  -- the fallback when the feature is off, the cursor was not on a task, or the
  -- task and its neighbor both disappeared.  Never raises.
  cursor_mod.restore(bufnr, cursor_snapshot)
end

--- Drop render state for a buffer WITHOUT mutating buffer lines.
--- Used on BufReadPre when Neovim is about to overwrite buffer contents from
--- disk: extmarks would otherwise survive the reload at clamped positions and
--- the next render's clear_buffer would trust those stale positions and delete
--- the wrong rows.
---
--- @param bufnr integer
function M.clear_state(bufnr)
  local draw = require("obsidian-tasks.render.draw")
  draw.clear_state(bufnr)
  require("obsidian-tasks.render.folds").clear_foldinfo(bufnr)
  M._buffer_state[bufnr] = nil
  -- Linger state is bound to the buffer's render lifecycle: a reload from disk
  -- (BufReadPre) or BufDelete invalidates any lingered rows, so drop them too.
  M._lingers[bufnr] = nil
  M._pending_lingers[bufnr] = nil
  M._query_cache[bufnr] = nil
  require("obsidian-tasks.index").clear_render_paths(bufnr)
end

--- Clear all renders for a buffer and drop orchestrator state.
---
--- @param bufnr integer
function M.clear_buffer(bufnr)
  -- Suppress on_lines callbacks while we remove rendered lines so the listener
  -- does not detect managed-region row deletions as user edits and schedule a
  -- spurious revert.
  local revert = require("obsidian-tasks.render.revert")
  local hygiene = require("obsidian-tasks.render.hygiene")

  hygiene.with_clean_buffer(bufnr, function()
    revert.with_suppressed(bufnr, function()
      local draw = require("obsidian-tasks.render.draw")
      draw.clear(bufnr)
      require("obsidian-tasks.render.folds").clear_foldinfo(bufnr)
      M._buffer_state[bufnr] = nil
      -- Keep reverse index consistent: bufnr no longer has any active render.
      require("obsidian-tasks.index").clear_render_paths(bufnr)
      -- Drop invalid-field diagnostics tied to the cleared render.
      pcall(vim.diagnostic.reset, M._diag_ns, bufnr)
    end)
  end)
end

return M
