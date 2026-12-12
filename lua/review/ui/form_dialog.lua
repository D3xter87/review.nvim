-- Floating form: a column of fields followed by action lines. Every dialog
-- of the plugin is one: :ReviewCreate, :ReviewClose, :ReviewMerge (through
-- merge_dialog.lua).
--
-- Field kinds:
--   checkbox  a box. With `input` it carries a value as well (a commit
--             title, the issues to close): the line shows the value ticked
--             or not, so you can see what <Space> would accept.
--   text      a value typed into an input_prompt; the line shows its first
--             line, cut at 40 characters. `single_line` joins what was
--             typed into one line (titles).
--   choice    `field.pick(current, set)` picks the value; `set(value, hint,
--             display)` stores it and redraws; `set(nil)` keeps the old one
--             (a cancelled picker). A value that is not a string (a list, a
--             record, false for none) needs `display`, the text shown for it
--             ("" shows `empty`).
-- A field with `hidden = true` is neither drawn nor returned.
--
-- Keys (the same in every dialog, see review.ui.float):
--   <Space>              toggle a checkbox, nothing else. A box with a value
--                        is ticked with the value it shows; with no value
--                        yet it stays off (press <CR> to enter one).
--   <CR> / e             on a field: edit it -- a text prompt, a picker, a
--                        plain box flips; a box with a value opens its
--                        prompt and is ticked once something is entered.
--   <CR>                 on an action line: submit (after `validate`).
--   <Esc> / <C-c> / q    cancel
--
-- `header` is a string, a list of lines, or a function of the current
-- values returning the lines; `refresh()` on the third value `open`
-- returns redraws it (and resizes the float) once what it reads changed.

local M = {}

local float = require("review.ui.float")
local input_prompt = require("review.ui.input_prompt")
local notify_util = require("review.util.notify")

---What a checkbox with a value prompts for and how it shows it.
---@class ReviewFormInput
---@field value any                     the value; nil / "" / {} = none yet
---@field prompt string|nil             input_prompt title (default: the label)
---@field single_line boolean|nil       what is typed becomes one line
---@field filetype string|nil           of the prompt (default markdown)
---@field read (fun(lines: string[]): any)|nil      typed lines -> value (default: the text)
---@field lines (fun(value: any): string[])|nil     value -> prompt prefill (default: its lines)
---@field show (fun(value: any): string)|nil        value -> the line (default: first line, cut)
---@field off_note string|nil           added to the "nothing entered" warning

---@class ReviewFormField
---@field id string
---@field kind "checkbox"|"text"|"choice"
---@field label string
---@field value any            boolean for checkbox, string otherwise
---@field input ReviewFormInput|nil  checkbox only: the value it carries
---@field hint string|nil      shown after the value (choice / text)
---@field display string|nil   shown instead of the value (choice)
---@field empty string|nil     shown when a text value is empty (default "(none)")
---@field single_line boolean|nil
---@field prompt string|nil    input_prompt title for a text field (default: label)
---@field pick (fun(current: any, set: fun(value: any, hint: string|nil)))|nil
---@field hidden boolean|nil

local function is_empty(v)
  return v == nil or v == false or v == "" or (type(v) == "table" and next(v) == nil)
end

---First line, cut at 40 characters; "…" stands for what was cut.
local function short(value)
  local first = (value or ""):match("^[^\r\n]*")
  local cut = vim.fn.strcharpart(first, 0, 40)
  return cut .. (cut ~= value and "…" or "")
end

---Typed lines -> text: one line (titles) or the trimmed block.
local function read_text(lines, single_line)
  if not single_line then return vim.trim(table.concat(lines, "\n")) end
  local parts = {}
  for _, line in ipairs(lines) do
    line = vim.trim(line)
    if line ~= "" then table.insert(parts, line) end
  end
  return table.concat(parts, " ")
end

---@param opts {
---  title: string,
---  header: string|string[]|(fun(values: table): string[])|nil,  -- lines above the fields
---  fields: ReviewFormField[],
---  actions: { id: string, label: string }[],
---  start: "first_field"|"first_action"|nil,  -- where the cursor starts (default first_field)
---  validate: (fun(values: table): string|nil)|nil,
---  on_submit: fun(action_id: string, values: table),
---  on_cancel: (fun())|nil,
---}
---`values[id]` is the field's value; for a checkbox with `input` it is the
---input's value when ticked and false when not.
function M.open(opts)
  local fields = {}
  for _, f in ipairs(opts.fields or {}) do
    if not f.hidden then table.insert(fields, vim.deepcopy(f)) end
  end
  local by_id = {}
  for _, f in ipairs(fields) do by_id[f.id] = f end

  local label_width, has_box = 0, false
  for _, f in ipairs(fields) do
    if f.kind == "checkbox" then
      has_box = true
    else
      label_width = math.max(label_width, vim.fn.strdisplaywidth(f.label))
    end
  end

  local buf = float.buf("review-form")

  -- line_targets[i] = { kind = "field"|"action"|"info", id = ... }
  local line_targets = {}

  local function values()
    local out = {}
    for _, f in ipairs(fields) do
      if f.kind == "checkbox" and f.input then
        out[f.id] = f.value and f.input.value or false
      else
        out[f.id] = f.value
      end
    end
    return out
  end

  local function header_lines()
    local h = opts.header
    if type(h) == "function" then
      local ok, res = pcall(h, values())
      h = ok and res or nil
    end
    if type(h) == "string" then return { h } end
    return type(h) == "table" and h or {}
  end

  local function field_line(f)
    if f.kind == "checkbox" then
      local text = string.format("    %s %s", f.value and "[x]" or "[ ]", f.label)
      local inp = f.input
      if inp and not is_empty(inp.value) then
        text = text .. ": " .. (inp.show and inp.show(inp.value) or short(inp.value))
      end
      return text
    end
    local value = f.display
    if value == nil then value = type(f.value) == "string" and f.value or "" end
    local shown = value ~= "" and short(value) or (f.empty or "(none)")
    local pad = string.rep(" ", label_width - vim.fn.strdisplaywidth(f.label))
    local text = string.format("    %s:%s  %s", f.label, pad, shown)
    if f.hint and f.hint ~= "" then text = text .. "  " .. f.hint end
    return text
  end

  local win
  local function render()
    if not vim.api.nvim_buf_is_valid(buf) then return end
    -- A header that changes height shifts every line below it: keep the
    -- cursor on the field (or action) it was on, not on its line number.
    local under_cursor
    if win and vim.api.nvim_win_is_valid(win) then
      under_cursor = line_targets[vim.api.nvim_win_get_cursor(win)[1]]
    end
    local lines = {}
    line_targets = {}
    local function push(text, target)
      table.insert(lines, text)
      line_targets[#lines] = target
    end

    local header = header_lines()
    for _, h in ipairs(header) do push("  " .. h, { kind = "info" }) end
    if #header > 0 then push("", { kind = "info" }) end
    for _, f in ipairs(fields) do push(field_line(f), { kind = "field", id = f.id }) end
    push("", { kind = "info" })
    for _, a in ipairs(opts.actions or {}) do
      push(string.format("    ▶ %s", a.label), { kind = "action", id = a.id })
    end

    vim.api.nvim_set_option_value("modifiable", true, { buf = buf })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_set_option_value("modifiable", false, { buf = buf })

    -- A header that grows or shrinks must not push the actions out of view.
    if win and vim.api.nvim_win_is_valid(win) then
      float.resize(win, math.min(#lines, math.floor(vim.o.lines * 0.6)))
      if under_cursor and under_cursor.kind ~= "info" then
        for i, t in ipairs(line_targets) do
          if t.kind == under_cursor.kind and t.id == under_cursor.id then
            pcall(vim.api.nvim_win_set_cursor, win, { i, 0 })
            break
          end
        end
      end
    end
  end
  render()

  local hints = {}
  if has_box then table.insert(hints, "<Space>=toggle") end
  if #fields > 0 then table.insert(hints, "<CR>/e=edit") end
  table.insert(hints, "<CR> on ▶=run")
  table.insert(hints, float.CANCEL)

  win = float.open(buf, {
    title = opts.title or "Form",
    footer = float.footer(hints),
    width = math.max(60, math.floor(vim.o.columns * 0.5)),
    height = math.min(#line_targets, math.floor(vim.o.lines * 0.6)),
  })

  local want = opts.start == "first_action" and "action" or "field"
  for i, t in ipairs(line_targets) do
    if t.kind == want then
      pcall(vim.api.nvim_win_set_cursor, win, { i, 0 })
      break
    end
  end

  local life = float.lifetime(win, opts.on_cancel)
  local closed = life.is_closed

  local function current_target()
    return line_targets[vim.api.nvim_win_get_cursor(win)[1]]
  end

  -- Prompts and pickers open windows of their own; hand focus back to the
  -- form rather than to whatever sits underneath.
  local function refocus()
    if not closed() and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_set_current_win(win)
    end
  end

  local function edit_text(f)
    input_prompt.open({
      title = f.prompt or f.label,
      prefill = (f.value or "") ~= "" and vim.split(f.value, "\r?\n") or nil,
      on_submit = function(lines)
        refocus()
        if closed() then return end
        f.value = read_text(lines, f.single_line)
        render()
      end,
      on_cancel = refocus,
    })
  end

  -- A box with a value: prompt for it (prefilled with what it shows) and
  -- tick the box once something is entered. Entering nothing turns it off;
  -- cancelling leaves it as it was.
  local function edit_input(f)
    local inp = f.input
    local prefill
    if not is_empty(inp.value) then
      prefill = inp.lines and inp.lines(inp.value) or vim.split(inp.value, "\r?\n")
    end
    input_prompt.open({
      title = inp.prompt or f.label,
      filetype = inp.filetype,
      prefill = prefill,
      on_submit = function(lines)
        refocus()
        if closed() then return end
        local value
        if inp.read then value = inp.read(lines) else value = read_text(lines, inp.single_line) end
        if is_empty(value) then
          f.value = false
          render()
          return notify_util.warn(("nothing entered - \"%s\" is off%s")
            :format(f.label, inp.off_note and (", " .. inp.off_note) or ""))
        end
        inp.value = value
        f.value = true
        render()
      end,
      on_cancel = refocus,
    })
  end

  local function edit_field(f)
    if f.kind == "checkbox" then
      if f.input then return edit_input(f) end
      f.value = not f.value
      return render()
    end
    if f.kind == "text" then return edit_text(f) end
    if f.kind == "choice" and f.pick then
      f.pick(f.value, function(value, hint, display)
        vim.schedule(function()
          refocus()
          if closed() or value == nil then return end
          f.value = value
          f.hint = hint
          f.display = display
          render()
        end)
      end)
    end
  end

  local function toggle()
    local t = current_target()
    local f = t and t.kind == "field" and by_id[t.id]
    if not f or f.kind ~= "checkbox" then return end
    if not f.value and f.input and is_empty(f.input.value) then
      return notify_util.warn(("\"%s\" has no value to accept yet - <CR> or e to enter one"):format(f.label))
    end
    f.value = not f.value
    render()
  end

  local function edit()
    local t = current_target()
    if t and t.kind == "field" then edit_field(by_id[t.id]) end
  end

  local function activate()
    local t = current_target()
    if not t then return end
    if t.kind == "field" then return edit_field(by_id[t.id]) end
    if t.kind ~= "action" then return end
    local v = values()
    local problem = opts.validate and opts.validate(v)
    if problem then return notify_util.warn(problem) end
    life.close()
    opts.on_submit(t.id, v)
  end

  float.map(buf, "<Space>", toggle)
  float.map(buf, "<CR>", activate)
  float.map(buf, "e", edit)
  float.map(buf, { "<Esc>", "<C-c>", "q" }, life.cancel)

  return buf, win, {
    refresh = function()
      if not closed() then render() end
    end,
    is_open = function() return not closed() end,
  }
end

return M
