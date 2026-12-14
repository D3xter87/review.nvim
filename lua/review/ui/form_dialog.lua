-- Floating form: a column of fields followed by action lines. Every dialog
-- of the plugin is one: :ReviewCreate, :ReviewClose, :ReviewMerge (through
-- merge_dialog.lua).
--
-- The same layout everywhere: the header (which branches), the fields with
-- a value (text, choice, a box with a value), the plain boxes, the action
-- lines -- fields are put in that order whatever order they are given in.
-- Two columns: the labels, then the values, every value starting in the
-- same column; a long value is cut, or wrapped under itself with
-- `max_lines`.
--
-- Field kinds:
--   checkbox  a box. With `input` it carries a value as well (a commit
--             title, the issues to close), shown in the value column
--             ticked or not, so you can see what <Space> would accept.
--   text      a value typed into an input_prompt; the line shows its first
--             line, cut at 40 characters -- or with `max_lines` all of it,
--             wrapped to the window over up to that many lines (titles 2,
--             descriptions 4). `single_line` joins what was typed into one
--             line (titles).
--   choice    `field.pick(current, set)` picks the value; `set(value, hint,
--             display)` stores it and redraws; `set(nil)` keeps the old one
--             (a cancelled picker). A value that is not a string (a list, a
--             record, false for none) needs `display`, the text shown for it
--             ("" shows `empty`). `max_lines` as for text.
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
--
-- One form at a time (see review.ui.float): `open` while a form is up opens
-- nothing and hands back the one that is there.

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
---@field empty string|nil              shown while there is no value (default "(none)")
---@field prefill (fun(values: table, cb: fun(text: any, is_default: boolean|nil)))|nil
---                                     with no value yet: what the prompt starts with.
---                                     `is_default`: it is what the forge would use anyway,
---                                     so submitting it unchanged leaves the box off.
---@field max_lines integer|nil         the value wrapped to the window's width over at
---                                     most this many lines (default: first line, cut)

---@class ReviewFormField
---@field id string
---@field kind "checkbox"|"text"|"choice"
---@field label string
---@field value any            boolean for checkbox, string otherwise
---@field input ReviewFormInput|nil  checkbox only: the value it carries
---@field hint string|nil      shown after the value (choice / text)
---@field display string|nil   shown instead of the value (choice)
---@field empty string|nil     shown when a text value is empty (default "(none)")
---@field max_lines integer|nil  text / choice: the value wrapped to the window's
---                            width over at most this many lines (default: its
---                            first line, cut at 40 characters)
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

---`text` wrapped at word boundaries into lines of at most `width` cells,
---at most `max` of them; a cut ends in "…". Blank lines are left out (the
---preview is short), runs of spaces collapse, a word wider than a line is
---broken. Exposed for tests.
---@param text string
---@param width integer
---@param max integer
---@return string[]
function M._wrap(text, width, max)
  width = math.max(width, 2)
  local out, cut = {}, false
  local function emit(line)
    if #out == max then cut = true; return end
    table.insert(out, line)
  end
  for _, para in ipairs(vim.split(text, "\r?\n")) do
    local line = ""
    for word in para:gmatch("%S+") do
      while vim.fn.strdisplaywidth(word) > width do
        if line ~= "" then emit(line); line = "" end
        local n = vim.fn.strchars(word)
        local take = n
        while take > 1 and vim.fn.strdisplaywidth(vim.fn.strcharpart(word, 0, take)) > width do
          take = take - 1
        end
        emit(vim.fn.strcharpart(word, 0, take))
        word = vim.fn.strcharpart(word, take)
      end
      if line == "" then
        line = word
      elseif vim.fn.strdisplaywidth(line .. " " .. word) <= width then
        line = line .. " " .. word
      else
        emit(line)
        line = word
      end
    end
    if line ~= "" then emit(line) end
  end
  if cut and #out > 0 then
    local last = out[#out]
    while vim.fn.strdisplaywidth(last .. "…") > width and vim.fn.strchars(last) > 0 do
      last = vim.fn.strcharpart(last, 0, vim.fn.strchars(last) - 1)
    end
    out[#out] = last .. "…"
  end
  return out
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
---With a form already open nothing opens: its buffer, window and handle are
---returned, and neither `on_submit` nor `on_cancel` of this call ever runs.
function M.open(opts)
  local title = opts.title or "Form"
  local open_form = float.on_screen("form", title)
  if open_form then return open_form.buf, open_form.win, open_form.handle end

  -- One order in every dialog: the fields with a value (text, choice, a box
  -- with a value) first, the plain boxes after them, each group in the
  -- order given.
  local fields, boxes = {}, {}
  for _, f in ipairs(opts.fields or {}) do
    if not f.hidden then
      table.insert((f.kind == "checkbox" and not f.input) and boxes or fields, vim.deepcopy(f))
    end
  end
  vim.list_extend(fields, boxes)
  local by_id = {}
  for _, f in ipairs(fields) do by_id[f.id] = f end

  -- Two columns: labels, then values, all starting in one column. A box
  -- with a value has its box in the label column ("[x] Title");
  -- a plain box has no value and takes no part.
  local label_width, has_box = 0, false
  for _, f in ipairs(fields) do
    if f.kind == "checkbox" then
      has_box = true
      if f.input then
        label_width = math.max(label_width, vim.fn.strdisplaywidth("[ ] " .. f.label))
      end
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

  local hints = {}
  if has_box then table.insert(hints, "<Space>=toggle") end
  if #fields > 0 then table.insert(hints, "<CR>/e=edit") end
  table.insert(hints, "<CR> on ▶=run")
  table.insert(hints, float.CANCEL)
  local footer = float.footer(hints)
  local width = float.width(math.max(60, math.floor(vim.o.columns * 0.5)), footer)

  ---`prefix` and `text` wrapped after it, continuation lines indented to
  ---line up under the text.
  ---@return string[]
  local function wrapped_after(prefix, text, max)
    local indent = vim.fn.strdisplaywidth(prefix)
    -- One cell spare: the cursor sits past the end of a full line.
    local out = {}
    for i, line in ipairs(M._wrap(text, width - indent - 1, max)) do
      table.insert(out, (i == 1 and prefix or string.rep(" ", indent)) .. line)
    end
    return out
  end

  ---`label` and `value` in the two columns: the label padded so that every
  ---value starts in the same column, the value cut (or, with `max`,
  ---wrapped), `empty` in its place when there is none.
  ---@return string[]
  local function columns(label, value, max, empty, hint)
    local pad = string.rep(" ", label_width - vim.fn.strdisplaywidth(label))
    local prefix = string.format("    %s:%s  ", label, pad)
    hint = (hint and hint ~= "") and ("  " .. hint) or ""
    if value ~= "" and max then
      local out = wrapped_after(prefix, value, max)
      out[#out] = out[#out] .. hint
      return out
    end
    return { prefix .. (value ~= "" and short(value) or (empty or "(none)")) .. hint }
  end

  ---The field's lines: one, or its value over several (see max_lines).
  ---@return string[]
  local function field_lines(f)
    if f.kind == "checkbox" then
      local box = (f.value and "[x] " or "[ ] ") .. f.label
      local inp = f.input
      if not inp then return { "    " .. box } end
      local value = ""
      if not is_empty(inp.value) then
        value = inp.show and inp.show(inp.value) or inp.value
      end
      return columns(box, value, inp.max_lines, inp.empty)
    end
    local value = f.display
    if value == nil then value = type(f.value) == "string" and f.value or "" end
    return columns(f.label, value, f.max_lines, f.empty, f.hint)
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
    for _, f in ipairs(fields) do
      -- Every line of a field leads to it: <CR> on a continuation edits it.
      for _, text in ipairs(field_lines(f)) do push(text, { kind = "field", id = f.id }) end
    end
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

  win = float.open(buf, {
    title = title,
    footer = footer,
    width = width,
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
  local function read_input(inp, lines)
    if inp.read then return inp.read(lines) end
    return read_text(lines, inp.single_line)
  end

  local function to_lines(inp, value)
    return inp.lines and inp.lines(value) or vim.split(value, "\r?\n")
  end

  ---@param prefilled any  the forge's default the prompt starts with
  local function prompt_input(f, prefill, prefilled)
    local inp = f.input
    input_prompt.open({
      title = inp.prompt or f.label,
      filetype = inp.filetype,
      prefill = prefill,
      on_submit = function(lines)
        refocus()
        if closed() then return end
        local value = read_input(inp, lines)
        -- Looked at and left as it was: the box stays off, so the forge
        -- writes it itself (on GitLab a lone title would drop the rest).
        if prefilled ~= nil and vim.deep_equal(value, prefilled) then
          return notify_util.warn(("\"%s\" unchanged - the default is used"):format(f.label))
        end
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

  -- A box with a value: prompt for it -- prefilled with its value, or with
  -- nothing entered yet with what `inp.prefill` gives (the forge's default,
  -- possibly still on its way) -- and tick it once something is entered.
  local prefilling = false
  local function edit_input(f)
    local inp = f.input
    if not is_empty(inp.value) or not inp.prefill then
      return prompt_input(f, not is_empty(inp.value) and to_lines(inp, inp.value) or nil)
    end
    -- One prompt at a time, even with several waiting for their text.
    if prefilling then return end
    prefilling = true
    inp.prefill(values(), function(text, is_default)
      vim.schedule(function()
        prefilling = false
        if closed() then return end
        refocus()
        if is_empty(text) then return prompt_input(f, nil) end
        local lines = to_lines(inp, text)
        prompt_input(f, lines, is_default and read_input(inp, lines) or nil)
      end)
    end)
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

  local handle = {
    refresh = function()
      if not closed() then render() end
    end,
    is_open = function() return not closed() end,
  }
  float.track("form", { title = title, buf = buf, win = win, is_closed = closed, handle = handle })
  return buf, win, handle
end

return M
