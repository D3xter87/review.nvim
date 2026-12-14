-- Floating multi-line input. Submit in normal mode via <CR> (so <CR> in insert
-- mode still inserts a newline — the body is markdown), or via <C-s> in either
-- normal or insert mode (like lazygit's commit). Cancel via <Esc>/<C-c>/q in
-- normal mode. The keys are in the footer, as in every dialog (see
-- review.ui.float).
--
-- NOTE: <C-s> in a terminal is swallowed by TTY flow control (XOFF) unless the
-- user runs `stty -ixon`. It works out of the box in GUIs (Neovide, etc.).
--
-- One prompt at a time (see review.ui.float): `open` while a prompt is up
-- opens nothing and returns the one that is there, so what is being typed
-- in it is neither covered nor lost; neither `on_submit` nor `on_cancel` of
-- that call ever runs.

local M = {}

local float = require("review.ui.float")

---@param opts {
---  title: string,
---  prefill: string[]|nil,
---  filetype: string|nil,
---  on_submit: fun(lines: string[]),
---  on_cancel: (fun()) | nil,
---}
function M.open(opts)
  opts = opts or {}
  local title = opts.title or "input"
  local open_prompt = float.on_screen("prompt", title)
  if open_prompt then return open_prompt.buf, open_prompt.win end

  local prefill = opts.prefill or {}
  local filetype = opts.filetype or "markdown"

  local buf = float.buf(filetype)
  if #prefill > 0 then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, prefill)
  end

  local win = float.open(buf, {
    title = title,
    footer = float.footer({ "<C-s>=submit", "normal: <CR>=submit", float.CANCEL }),
    width = math.floor(vim.o.columns * 0.6),
    height = math.max(8, math.floor(vim.o.lines * 0.4)),
    cursorline = false,
    wrap = true,
  })

  local life = float.lifetime(win, opts.on_cancel)
  float.track("prompt", { title = title, buf = buf, win = win, is_closed = life.is_closed })

  local function submit()
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    -- Leave insert mode before closing, so submitting via <C-s> from insert
    -- doesn't leave the underlying buffer stuck in insert mode.
    vim.cmd("stopinsert")
    life.close()
    opts.on_submit(lines)
  end

  float.map(buf, "<CR>", submit)
  -- <C-s> submits from both normal and insert mode (lazygit-style commit).
  float.map(buf, "<C-s>", submit, { "n", "i" })
  float.map(buf, { "<Esc>", "<C-c>", "q" }, life.cancel)

  -- Start in insert mode at end of buffer.
  if #prefill == 0 then
    vim.cmd("startinsert")
  else
    -- For prefilled (suggestion) — leave in normal mode so <CR>=submit is
    -- immediately available; user can press `i` to edit.
    vim.api.nvim_win_set_cursor(win, { #prefill, 0 })
  end

  return buf, win
end

return M
