-- Floating file picker: the changed files of an MR as a tree, to tick the
-- ones an AI review reads (|review-ai-select|). Above the tree it keeps
-- count of what is ticked -- size, estimated tokens and cost -- against the
-- limits, so it is seen before anything is sent whether the run fits.
--
--    Model     claude · opus
--    Selected  12 of 40 files · 310 kB of 400 kB
--    Estimate  ≈ 112k input tokens · ≈ $1.70 of $3.00 at list price
--    State     FITS (90 kB and $1.30 to spare)
--
--    [ ] Ignore the limits for this review
--
--    [-] lua/review/                    182 kB
--      [x] ai/diff.lua                   12 kB
--      [ ] ui/bottom_panel.lua           96 kB
--    [ ] package-lock.json              640 kB  (ai.exclude)
--     ·  assets/logo.png                        (binary)
--
--      ▶ Run AI review
--
-- A directory's box: [x] every file in it is ticked, [-] some are, [ ] none
-- is. <Space> on a directory ticks all of its files, or unticks them when
-- all were ticked. A file `ai.exclude` names is shown muted and unticked; it
-- can be ticked by hand for this one run, and ticking its directory leaves
-- it alone. A file with no text to send (binary, a mode change) has no box.
--
-- Keys as in every dialog (see review.ui.float), plus two of its own:
--   <Space>              tick / untick the file, the directory, the option
--   <CR> / e             the same on a box; on Model: choose another; on
--                        the action line <CR> starts the review
--   a                    tick every file / untick them all
--   <Tab>                fold / unfold the directory
--   <Esc> / <C-c> / q    cancel -- nothing is sent
--
-- This module draws and counts boxes. What a selection costs and whether it
-- fits is the caller's to say (`opts.assess`), so nothing about models,
-- prices or limits lives here.

local M = {}

local float = require("review.ui.float")
local notify_util = require("review.util.notify")
local panel_hl = require("review.ui.panel_highlights")

local FT = "review-files"
local NS = vim.api.nvim_create_namespace("review_file_select")

local TAGS = { excluded = "(ai.exclude)", binary = "(binary)", empty = "(mode only)" }
local TAG_WIDTH = 12
local SIZE_WIDTH = 8
local LABEL_WIDTH = 10

---"12 kB", "3.4 kB", "512 B".
---@param bytes number
---@return string
function M._size(bytes)
  if bytes < 1024 then return string.format("%d B", bytes) end
  local kb = bytes / 1024
  if kb < 10 then return (string.format("%.1f kB", kb):gsub("%.0 kB$", " kB")) end
  if kb < 10000 then return string.format("%.0f kB", kb) end
  return string.format("%.1f MB", kb / 1024)
end

---"112k", "1.2M", "950".
---@param n number
---@return string
function M._count(n)
  if n < 1000 then return string.format("%d", n) end
  if n < 999500 then return string.format("%.0fk", n / 1000) end
  return (string.format("%.1fM", n / 1e6):gsub("%.0M$", "M"))
end

---@class ReviewFileNode
---@field dir boolean
---@field name string             what the row shows: "lua/review/", "diff.lua"
---@field path string             a directory's path, a file's path
---@field depth integer
---@field children ReviewFileNode[]|nil
---@field entry table|nil         the file's ReviewAiDiffEntry
---@field leaves table[]|nil      a directory's files, all the way down

---The files as a tree: directories before files, each sorted by name, and a
---directory that holds nothing but one directory drawn as one row with it
---("lua/review/"). Exposed for tests.
---@param entries table[]  ReviewAiDiffEntry
---@return ReviewFileNode[] top
function M._tree(entries)
  local root = { dirs = {}, files = {}, order = {} }
  for _, entry in ipairs(entries) do
    local at = root
    local parts = vim.split(entry.path, "/", { plain = true })
    for i = 1, #parts - 1 do
      local name = parts[i]
      if not at.dirs[name] then
        at.dirs[name] = { dirs = {}, files = {}, order = {} }
        table.insert(at.order, name)
      end
      at = at.dirs[name]
    end
    table.insert(at.files, { name = parts[#parts], entry = entry })
  end

  local function convert(raw, prefix, depth)
    local nodes = {}
    table.sort(raw.order)
    for _, name in ipairs(raw.order) do
      local child, shown = raw.dirs[name], name
      local path = prefix .. name
      -- A chain of lone directories is one row.
      while #child.files == 0 and #child.order == 1 do
        local only = child.order[1]
        shown = shown .. "/" .. only
        path = path .. "/" .. only
        child = child.dirs[only]
      end
      local node = { dir = true, name = shown .. "/", path = path, depth = depth }
      node.children = convert(child, path .. "/", depth + 1)
      node.leaves = {}
      for _, c in ipairs(node.children) do
        if c.dir then vim.list_extend(node.leaves, c.leaves) else table.insert(node.leaves, c.entry) end
      end
      table.insert(nodes, node)
    end
    table.sort(raw.files, function(a, b) return a.name < b.name end)
    for _, file in ipairs(raw.files) do
      table.insert(nodes, { dir = false, name = file.name, path = file.entry.path, depth = depth, entry = file.entry })
    end
    return nodes
  end
  return convert(root, "", 0)
end

---Can the file be ticked at all, and does ticking its directory tick it?
local function tickable(entry) return entry.text ~= nil end
local function in_dir_toggle(entry) return entry.kind == "text" end

---A directory's box and the size its box stands for: the files ticking it
---ticks. Exposed for tests.
---@param node ReviewFileNode
---@param selected table<string, boolean>
---@return string box  "[x]" | "[-]" | "[ ]" | " · " (nothing in it to tick)
---@return integer bytes
function M._dir_state(node, selected)
  local own, own_ticked, other_ticked, bytes = 0, 0, 0, 0
  for _, entry in ipairs(node.leaves) do
    if in_dir_toggle(entry) then
      own = own + 1
      bytes = bytes + entry.bytes
      if selected[entry.path] then own_ticked = own_ticked + 1 end
    elseif tickable(entry) and selected[entry.path] then
      other_ticked = other_ticked + 1
    end
  end
  if own == 0 then return other_ticked > 0 and "[-]" or " · ", bytes end
  if own_ticked == own then return "[x]", bytes end
  if own_ticked == 0 and other_ticked == 0 then return "[ ]", bytes end
  return "[-]", bytes
end

---`text` cut to `width` cells, "…" for what was cut, padded to it.
local function fit(text, width)
  if vim.fn.strdisplaywidth(text) > width then
    local chars = vim.fn.strchars(text)
    while chars > 0 and vim.fn.strdisplaywidth(vim.fn.strcharpart(text, 0, chars)) > width - 1 do
      chars = chars - 1
    end
    text = vim.fn.strcharpart(text, 0, chars) .. "…"
  end
  return text .. string.rep(" ", width - vim.fn.strdisplaywidth(text))
end

---What the caller says about a selection (review.ai.estimate.verdict).
---@class ReviewFileAssessment
---@field diff_bytes integer
---@field limit_bytes number|nil
---@field tokens integer|nil
---@field cost_usd number|nil
---@field limit_cost number|nil
---@field cost_unchecked boolean|nil
---@field context_tokens integer|nil
---@field over_bytes number|nil
---@field over_cost number|nil
---@field ignored boolean|nil
---@field fits boolean

---The rows above the tree for an assessment. Exposed for tests.
---@param a ReviewFileAssessment
---@param ticked integer
---@param total integer
---@return { selected: string, estimate: string, state: string, ok: boolean, short: string, warning: string|nil }
function M._summary(a, ticked, total)
  local out = {}
  out.selected = string.format("%d of %d file%s · %s%s", ticked, total, total == 1 and "" or "s",
    M._size(a.diff_bytes), a.limit_bytes and (" of " .. M._size(a.limit_bytes)) or "")

  local estimate = {}
  if a.tokens then table.insert(estimate, "≈ " .. M._count(a.tokens) .. " input tokens") end
  if a.cost_usd then
    table.insert(estimate, string.format("≈ $%.2f%s at list price", a.cost_usd,
      a.limit_cost and string.format(" of $%.2f", a.limit_cost) or ""))
  else
    table.insert(estimate, "cost not known for this model"
      .. (a.cost_unchecked and string.format(" ($%.2f limit not checked)", a.limit_cost) or ""))
  end
  out.estimate = table.concat(estimate, " · ")

  if ticked == 0 then
    out.state, out.ok, out.short = "NOTHING SELECTED", false, "nothing selected"
  elseif a.ignored then
    out.state, out.ok, out.short = "LIMITS IGNORED", true, "limits ignored"
  elseif a.fits then
    local spare = {}
    if a.limit_bytes then table.insert(spare, M._size(a.limit_bytes - a.diff_bytes)) end
    if a.limit_cost and a.cost_usd then table.insert(spare, string.format("$%.2f", a.limit_cost - a.cost_usd)) end
    out.state = #spare > 0 and string.format("FITS (%s to spare)", table.concat(spare, " and "))
        or "FITS (no limit to check)"
    out.ok, out.short = true, "fits"
  else
    local over = {}
    if a.over_bytes then table.insert(over, "OVER THE LIMIT by " .. M._size(a.over_bytes)) end
    if a.over_cost then table.insert(over, string.format("OVER THE COST LIMIT by $%.2f", a.over_cost)) end
    out.state, out.ok, out.short = table.concat(over, ", "), false, "over the limit"
  end

  if a.tokens and a.context_tokens and a.tokens > a.context_tokens then
    out.warning = string.format("≈ %s tokens is more than the model reads at once (%s)",
      M._count(a.tokens), M._count(a.context_tokens))
  end
  return out
end

---@class ReviewFileSelectOpts
---@field title string
---@field entries table[]                      ReviewAiDiffEntry, in the diff's order
---@field selected table<string, boolean>|nil  ticked to begin with
---@field who fun(): string                    the Model row
---@field on_model (fun(done: fun()))|nil      <CR> on the Model row; calls `done` when the model was changed
---@field assess fun(selected: table<string, boolean>, ignore: boolean): ReviewFileAssessment
---@field action string|nil                    the action line (default "Run AI review")
---@field on_submit fun(selected: table<string, boolean>, ignore: boolean)
---@field on_cancel (fun())|nil

---Opens the picker. One form at a time (see review.ui.float): while one is
---up, nothing opens and the one that is there is returned.
---@param opts ReviewFileSelectOpts
---@return table|nil handle  { buf, win, rows(), selected(), ignore(), assessment(), is_closed() }
function M.open(opts)
  local title = vim.trim(opts.title or "Files")
  local open_form = float.on_screen("form", title)
  if open_form then return open_form end

  panel_hl.setup_groups()
  local entries = opts.entries or {}
  local tree = M._tree(entries)
  local selected = vim.deepcopy(opts.selected or {})
  local ignore = false
  local folded = {} -- directory path -> true
  local total = 0
  for _, entry in ipairs(entries) do
    if tickable(entry) then total = total + 1 else selected[entry.path] = nil end
  end

  local footer = float.footer({ "<Space>=toggle", "a=all/none", "<Tab>=fold", "<CR>=edit/run", float.CANCEL })
  local width = float.width(math.min(110, math.max(72, math.floor(vim.o.columns * 0.6))), footer)
  local buf = float.buf(FT)
  local win, rows, assessment, summary

  local function ticked_count()
    local n = 0
    for _, entry in ipairs(entries) do
      if tickable(entry) and selected[entry.path] then n = n + 1 end
    end
    return n
  end

  local function render()
    local under = win and vim.api.nvim_win_is_valid(win) and rows
        and rows[vim.api.nvim_win_get_cursor(win)[1]] or nil

    assessment = opts.assess(selected, ignore)
    summary = M._summary(assessment, ticked_count(), total)

    rows = {}
    local lines, marks = {}, {}
    local function push(text, row, groups)
      table.insert(lines, text)
      table.insert(rows, row)
      for _, g in ipairs(groups or {}) do table.insert(marks, { #lines - 1, g[1], g[2], g[3] }) end
    end
    local function info(label, value, group, id)
      local text = " " .. label .. string.rep(" ", LABEL_WIDTH - #label) .. value
      push(text, { kind = id and "model" or "info", id = id }, {
        { 1, 1 + #label, "ReviewMuted" },
        group and { 1 + LABEL_WIDTH, #text, group } or nil,
      })
    end

    info("Model", opts.who(), nil, "model")
    info("Selected", summary.selected)
    info("Estimate", summary.estimate)
    info("State", summary.state, summary.ok and "ReviewReady" or "ReviewBlocker")
    if summary.warning then info("Warning", summary.warning, "ReviewBlocker") end
    push("", { kind = "info" })
    push(string.format(" [%s] Ignore the limits for this review", ignore and "x" or " "), { kind = "option" })
    push("", { kind = "info" })

    local left_width = width - (SIZE_WIDTH + 2 + TAG_WIDTH + 1)
    local function tree_rows(nodes)
      for _, node in ipairs(nodes) do
        local indent = string.rep("  ", node.depth)
        if node.dir then
          local box, bytes = M._dir_state(node, selected)
          local text = fit(string.format(" %s%s %s", indent, box, node.name), left_width)
              .. string.format("%" .. SIZE_WIDTH .. "s", M._size(bytes))
              .. (folded[node.path] and string.format("  (%d files)", #node.leaves) or "")
          local name_at = 1 + #indent + #box + 1
          push(text, { kind = "dir", id = node.path, node = node }, {
            { name_at, math.min(name_at + #node.name, #text), "ReviewPath" },
          })
          if not folded[node.path] then tree_rows(node.children) end
        else
          local entry = node.entry
          local box = tickable(entry) and (selected[entry.path] and "[x]" or "[ ]") or " · "
          local tag = TAGS[entry.kind]
          local text = fit(string.format(" %s%s %s", indent, box, node.name), left_width)
              .. string.format("%" .. SIZE_WIDTH .. "s", tickable(entry) and M._size(entry.bytes) or "")
              .. (tag and ("  " .. tag) or "")
          local muted = entry.kind ~= "text" and not selected[entry.path]
          push(text, { kind = "file", id = entry.path, entry = entry },
            muted and { { 0, #text, "ReviewMuted" } } or nil)
        end
      end
    end
    tree_rows(tree)

    push("", { kind = "info" })
    push("   ▶ " .. (opts.action or "Run AI review"), { kind = "action" })

    vim.api.nvim_set_option_value("modifiable", true, { buf = buf })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
    vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
    for _, m in ipairs(marks) do
      pcall(vim.api.nvim_buf_set_extmark, buf, NS, m[1], m[2], { end_col = m[3], hl_group = m[4] })
    end

    if win and vim.api.nvim_win_is_valid(win) then
      float.resize(win, math.min(#lines, math.floor(vim.o.lines * 0.7)))
      -- The state rides in the border too: a long tree scrolls the rows
      -- above it out of sight.
      pcall(vim.api.nvim_win_set_config, win, {
        title = string.format(" %s - %s ", title, summary.short), title_pos = "center",
      })
      if under then
        for i, row in ipairs(rows) do
          if row.kind == under.kind and row.id == under.id then
            pcall(vim.api.nvim_win_set_cursor, win, { i, 0 })
            break
          end
        end
      end
    end
  end
  render()

  win = float.open(buf, {
    title = string.format("%s - %s", title, summary.short),
    footer = footer,
    width = width,
    height = math.min(#rows, math.floor(vim.o.lines * 0.7)),
  })

  -- What fits is ready to run: the cursor starts on the action line. What
  -- does not needs choosing first: on the first file.
  local start = summary.ok and "action" or "tree"
  for i, row in ipairs(rows) do
    if (start == "action" and row.kind == "action")
        or (start == "tree" and (row.kind == "dir" or row.kind == "file")) then
      pcall(vim.api.nvim_win_set_cursor, win, { i, 0 })
      break
    end
  end

  local life = float.lifetime(win, opts.on_cancel)
  local closed = life.is_closed
  float.track("form", { title = title, buf = buf, win = win, is_closed = closed })

  local function current()
    return rows[vim.api.nvim_win_get_cursor(win)[1]]
  end

  local function toggle()
    local row = current()
    if not row then return end
    if row.kind == "option" then
      ignore = not ignore
    elseif row.kind == "file" then
      if not tickable(row.entry) then
        return notify_util.warn(row.entry.kind == "binary" and "a binary file has no text to send"
          or "this change has no text to send")
      end
      selected[row.id] = (not selected[row.id]) or nil
    elseif row.kind == "dir" then
      local box = M._dir_state(row.node, selected)
      if box == " · " then
        return notify_util.warn("nothing in this directory is ticked with it - tick its files one by one")
      end
      -- Every file ticked: untick them all. Anything less: tick them all.
      -- A file `ai.exclude` names is unticked with the rest, never ticked.
      local on = box ~= "[x]"
      for _, entry in ipairs(row.node.leaves) do
        if in_dir_toggle(entry) then
          selected[entry.path] = on or nil
        elseif not on then
          selected[entry.path] = nil
        end
      end
    else
      return
    end
    render()
  end

  local function all_or_none()
    local every = true
    for _, entry in ipairs(entries) do
      if in_dir_toggle(entry) and not selected[entry.path] then every = false end
    end
    for _, entry in ipairs(entries) do
      if in_dir_toggle(entry) then
        selected[entry.path] = (not every) or nil
      elseif every then
        selected[entry.path] = nil
      end
    end
    render()
  end

  local function fold()
    local row = current()
    if not row or row.kind ~= "dir" then return end
    folded[row.id] = (not folded[row.id]) or nil
    render()
  end

  local function refocus()
    if not closed() and vim.api.nvim_win_is_valid(win) then vim.api.nvim_set_current_win(win) end
  end

  local function submit()
    if ticked_count() == 0 then
      return notify_util.warn("no file is ticked - tick what the review should read")
    end
    if not summary.ok then
      local over = {}
      if assessment.over_bytes then table.insert(over, M._size(assessment.over_bytes) .. " of diff") end
      if assessment.over_cost then table.insert(over, string.format("$%.2f", assessment.over_cost)) end
      return notify_util.warn(string.format(
        "the selection is over the limit by %s - untick files, or tick \"Ignore the limits\"",
        table.concat(over, " and ")))
    end
    local picked = {}
    for _, entry in ipairs(entries) do
      if tickable(entry) and selected[entry.path] then picked[entry.path] = true end
    end
    life.close()
    opts.on_submit(picked, ignore)
  end

  local function edit()
    local row = current()
    if not row then return end
    if row.kind == "model" then
      if not opts.on_model then return end
      return opts.on_model(function()
        vim.schedule(function()
          refocus()
          if not closed() then render() end
        end)
      end)
    end
    toggle()
  end

  local function activate()
    local row = current()
    if row and row.kind == "action" then return submit() end
    edit()
  end

  float.map(buf, "<Space>", toggle)
  float.map(buf, "<CR>", activate)
  float.map(buf, "e", edit)
  float.map(buf, "a", all_or_none)
  float.map(buf, "<Tab>", fold)
  float.map(buf, { "<Esc>", "<C-c>", "q" }, life.cancel)

  return {
    buf = buf,
    win = win,
    rows = function() return rows end,
    selected = function() return selected end,
    ignore = function() return ignore end,
    assessment = function() return assessment end,
    is_closed = closed,
    refresh = function()
      if not closed() then render() end
    end,
  }
end

return M
