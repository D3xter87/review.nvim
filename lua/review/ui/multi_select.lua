-- Floating checkbox picker. Reusable for labels / assignees / reviewers
-- (multi-select) and milestones / target branch (single-select via the
-- `single` flag). Keys as in every dialog (see review.ui.float):
--
--   <Space>          toggle the line (single: select it; again clears it)
--   <CR>             submit the ticks
--   <Esc>/<C-c>/q    cancel
--
-- The cursor starts on the first ticked line.
--
-- One picker at a time (see review.ui.float): `open` while a picker is up
-- opens nothing and returns the one that is there, with its ticks; neither
-- `on_submit` nor `on_cancel` of that call ever runs.

local M = {}

local float = require("review.ui.float")

---@class MultiSelectItem
---@field id any        unique identifier
---@field label string  display string

---@param opts {
---  title: string,
---  items: MultiSelectItem[],
---  selected_ids: table<any, boolean>|nil,
---  single: boolean|nil,
---  on_submit: fun(selected_ids: table<any, boolean>),
---  on_cancel: (fun()) | nil,
---}
function M.open(opts)
  opts = opts or {}
  local items = opts.items or {}
  local selected = vim.deepcopy(opts.selected_ids or {})
  local single = opts.single == true
  local title = opts.title or "Pick"

  local open_picker = float.on_screen("picker", title)
  if open_picker then return open_picker.buf, open_picker.win end

  if #items == 0 then
    vim.notify("nothing to pick", vim.log.levels.WARN, { title = "Review" })
    return
  end

  local buf = float.buf("review-pick")

  local function render()
    local lines = {}
    for _, it in ipairs(items) do
      local mark = selected[it.id] and "[x]" or "[ ]"
      table.insert(lines, string.format("  %s %s", mark, it.label))
    end
    vim.api.nvim_set_option_value("modifiable", true, { buf = buf })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  end
  render()

  local win = float.open(buf, {
    title = title,
    footer = float.footer(single
      and { "<Space>=select", "<CR>=done", float.CANCEL }
      or  { "<Space>=toggle", "<CR>=done", float.CANCEL }),
    width = math.max(40, math.floor(vim.o.columns * 0.4)),
    height = math.min(#items, math.floor(vim.o.lines * 0.6)),
  })

  for i, it in ipairs(items) do
    if selected[it.id] then
      pcall(vim.api.nvim_win_set_cursor, win, { i, 0 })
      break
    end
  end

  local life = float.lifetime(win, opts.on_cancel)
  float.track("picker", { title = title, buf = buf, win = win, is_closed = life.is_closed })

  local function toggle()
    local item = items[vim.api.nvim_win_get_cursor(win)[1]]
    if not item then return end
    if single then
      -- Replace current selection with this one (or clear if already selected).
      local was = selected[item.id]
      selected = {}
      if not was then selected[item.id] = true end
    else
      selected[item.id] = not selected[item.id] or nil
    end
    render()
  end

  local function submit()
    life.close()
    opts.on_submit(selected)
  end

  float.map(buf, "<Space>", toggle)
  float.map(buf, "<CR>", submit)
  float.map(buf, { "<Esc>", "<C-c>", "q" }, life.cancel)

  return buf, win
end

return M
