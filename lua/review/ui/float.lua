-- What the plugin's floating dialogs share: a scratch buffer, a centred
-- rounded window with the key hints in its footer, buffer-local maps and a
-- close that fires once. form_dialog, merge_dialog (through form_dialog),
-- multi_select and input_prompt are built on it, so they look and behave
-- alike.
--
-- The keys, everywhere:
--   <Space>              toggle the box under the cursor -- only toggle
--   <CR> / e             edit what is under the cursor (a box with a value
--                        is ticked and its value edited); on an action
--                        line <CR> runs it; in a picker <CR> confirms
--   <Esc> / <C-c> / q    cancel
--
-- One float of a kind -- a form, a picker, a prompt -- at a time in a
-- tabpage (see `M.on_screen`). The commands load their data before they
-- open one, so a command run twice would otherwise put a second, identical
-- float over the first once its data arrives: with none of what was ticked
-- or typed in the first, and that blank one is what gets submitted.

local M = {}

-- The floats on screen: { kind, title, buf, win, is_closed, order, ... }.
-- `order` counts them as they open, so the later of two is known to sit on
-- top.
local tracked = {}
local opened = 0

---The float of `kind` in the current tabpage -- a float belongs to the
---tabpage it was opened in, and one left open elsewhere is in nobody's way
---here. Forgets the ones that are gone.
local function find(kind)
  local tab = vim.api.nvim_get_current_tabpage()
  local found
  for i = #tracked, 1, -1 do
    local entry = tracked[i]
    if entry.is_closed() or not vim.api.nvim_win_is_valid(entry.win) then
      table.remove(tracked, i)
    elseif entry.kind == kind and vim.api.nvim_win_get_tabpage(entry.win) == tab then
      found = entry
    end
  end
  return found
end

---Whether focus is in a float lying over `entry`: one of ours opened after
---it, or a float that is not ours at all (a `vim.ui.select` picker).
local function covered(entry)
  local cur = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_config(cur).relative == "" then return false end
  for _, other in ipairs(tracked) do
    if other.win == cur then return other.order > entry.order end
  end
  return true
end

---The float of `kind` on screen in this tabpage, nil when there is none --
---then the caller opens its own and hands it to `M.track`. When there is
---one the caller opens nothing.
---
---Asked for with focus in it (or in a float over it) and under the same
---`title`, it is the same command arriving a second time: nothing is said.
---Anything else is a request made elsewhere, possibly for another target
---under the same title (a reply to another thread): the open float gets the
---focus -- unless a float over it has it -- and a warning names it, so what
---is typed next is not taken for the new request.
---@param kind "form"|"picker"|"prompt"
---@param title string|nil
---@return table|nil
function M.on_screen(kind, title)
  local entry = find(kind)
  if not entry then return nil end
  local on_it = vim.api.nvim_get_current_win() == entry.win or covered(entry)
  if not on_it then vim.api.nvim_set_current_win(entry.win) end
  if not on_it or vim.trim(title or "") ~= entry.title then
    require("review.util.notify").warn(("\"%s\" is open - finish or cancel it first"):format(entry.title))
  end
  return entry
end

---Puts `entry` among the floats on screen as the one of `kind`. Extra
---fields are kept for the caller (`M.on_screen` returns the same table).
---@param kind "form"|"picker"|"prompt"
---@param entry table  { title: string|nil, buf: integer, win: integer, is_closed: fun(): boolean }
---@return table entry
function M.track(kind, entry)
  opened = opened + 1
  entry.kind = kind
  entry.order = opened
  entry.title = vim.trim(entry.title or "")
  table.insert(tracked, entry)
  return entry
end

---@param filetype string
---@return integer buf
function M.buf(filetype)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
  vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
  vim.api.nvim_set_option_value("filetype", filetype, { buf = buf })
  return buf
end

---" <Space>=toggle  <CR>=done " from { "<Space>=toggle", "<CR>=done" }.
---@param hints string[]
---@return string
function M.footer(hints)
  return " " .. table.concat(hints, "  ") .. " "
end

M.CANCEL = "<Esc>/<C-c>/q=cancel"

---The width `open` gives a float asked for `width` with `footer`: wide
---enough for the key hints, as far as the screen goes. For content laid
---out to the window's width before it opens.
---@param width integer
---@param footer string
---@return integer
function M.width(width, footer)
  width = math.max(width, vim.fn.strdisplaywidth(footer) + 2)
  return math.min(width, vim.o.columns - 4)
end

---Opens `buf` in a centred, rounded float and focuses it.
---@param buf integer
---@param opts { title: string, footer: string, width: integer, height: integer, cursorline: boolean|nil, wrap: boolean|nil }
---@return integer win
function M.open(buf, opts)
  local width = M.width(opts.width, opts.footer)
  local height = math.max(1, math.min(opts.height, vim.o.lines - 4))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = " " .. vim.trim(opts.title) .. " ",
    title_pos = "center",
    footer = opts.footer,
    footer_pos = "center",
  })
  vim.api.nvim_set_option_value("cursorline", opts.cursorline ~= false, { win = win })
  vim.api.nvim_set_option_value("wrap", opts.wrap == true, { win = win })
  vim.api.nvim_set_option_value("number", false, { win = win })
  vim.api.nvim_set_option_value("relativenumber", false, { win = win })
  return win
end

---Re-centres `win` vertically at `height` rows (a form whose header grew).
---@param win integer
---@param height integer
function M.resize(win, height)
  height = math.max(1, math.min(height, vim.o.lines - 4))
  if height == vim.api.nvim_win_get_height(win) then return end
  local cfg = vim.api.nvim_win_get_config(win)
  vim.api.nvim_win_set_config(win, {
    relative = "editor",
    row = math.floor((vim.o.lines - height) / 2),
    col = cfg.col,
    width = cfg.width,
    height = height,
  })
end

---Normal-mode, buffer-local, nowait map. `keys` is one key or a list.
---@param buf integer
---@param keys string|string[]
---@param fn function
---@param modes string|string[]|nil  default "n"
function M.map(buf, keys, fn, modes)
  if type(keys) == "string" then keys = { keys } end
  for _, key in ipairs(keys) do
    vim.keymap.set(modes or "n", key, fn, { buffer = buf, silent = true, noremap = true, nowait = true })
  end
end

---Closing for a dialog: `close()` shuts the window without `on_cancel`;
---`cancel()` shuts it and calls `on_cancel`; closing the window any other
---way (`:q`, `<C-w>c`) counts as a cancel. `is_closed()` tells whether it is
---gone. The WinClosed handler is scoped to this window: the prompts and
---pickers a dialog opens close windows of their own.
---@param win integer
---@param on_cancel fun()|nil
---@return { close: fun(), cancel: fun(), is_closed: fun(): boolean }
function M.lifetime(win, on_cancel)
  local closed = false
  local function close()
    if closed then return end
    closed = true
    if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
  end
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      if closed then return end
      closed = true
      if on_cancel then on_cancel() end
    end,
  })
  return {
    close = close,
    cancel = function()
      if closed then return end
      close()
      if on_cancel then on_cancel() end
    end,
    is_closed = function() return closed end,
  }
end

return M
