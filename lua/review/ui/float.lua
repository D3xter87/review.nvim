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

local M = {}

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
