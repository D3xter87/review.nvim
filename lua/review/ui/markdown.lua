-- Markdown for the panel's rows: a note's body or the MR's description
-- broken to the panel's width, with its inline markup (`code`, **strong**,
-- *emphasis*, ~~strike~~, links) and the markers of its blocks (headings,
-- lists, quotes, fenced code) coloured, and a <br> taken for the line break
-- it is on the forge.
--
-- The Notes and Info rows are a list, not a markdown document: a body sits
-- under its thread's head, indented, the description under the MR's fields,
-- and a markdown parser would take most of it for code. So the markup is
-- found here, line by line, and comes back as marks for extmarks. (The AI
-- summary IS a document and is shown as one: |review-panel-ai|.)

local M = {}

local cells = vim.fn.strdisplaywidth

-- A byte that no text has: what is found is blanked out with it, so a later
-- pass does not find it again.
local MASK = "\1"

local function blank(s, from, to)
  if to < from then return s end
  return s:sub(1, from - 1) .. string.rep(MASK, to - from + 1) .. s:sub(to + 1)
end

local function is_space(ch) return ch == "" or ch:match("%s") ~= nil end
local function is_word(ch) return ch ~= "" and ch:match("[%w\128-\255]") ~= nil end

---Runs of `delim` .. text .. `delim` in `masked`.
---@param masked string
---@param delim string     "**", "__", "*", "_", "~~"
---@param word_bound boolean  the run may not start or end inside a word (`_`)
---@param each fun(open: integer, close: integer)  1-based starts of both delimiters
---@return string masked  with the delimiters found blanked out
local function pairs_of(masked, delim, word_bound, each)
  local n, at = #delim, 1
  while true do
    local open = masked:find(delim, at, true)
    if not open then break end
    local before, after = masked:sub(open - 1, open - 1), masked:sub(open + n, open + n)
    local opens = not is_space(after) and after ~= MASK and after ~= delim:sub(1, 1)
        and not (word_bound and is_word(before))
    local close
    if opens then
      local from = open + n + 1
      while true do
        local c = masked:find(delim, from, true)
        if not c then break end
        local prev, nxt = masked:sub(c - 1, c - 1), masked:sub(c + n, c + n)
        if not is_space(prev) and prev ~= MASK and not (word_bound and is_word(nxt)) then
          close = c
          break
        end
        from = c + 1
      end
    end
    if close then
      each(open, close)
      masked = blank(blank(masked, open, open + n - 1), close, close + n - 1)
      at = close + n
    else
      at = open + n
    end
  end
  return masked
end

---The `code` spans of `masked`: a run of backticks up to the next run of
---the same length.
---@param masked string
---@param each fun(open_s: integer, open_e: integer, close_s: integer, close_e: integer)|nil
---  1-based, inclusive: the opening and the closing run
---@return string masked  with the spans blanked out, backticks included
local function code_spans(masked, each)
  local at = 1
  while true do
    local s, e = masked:find("`+", at)
    if not s then break end
    local n, close_s, close_e = e - s + 1, nil, nil
    local from = e + 1
    while true do
      local cs, ce = masked:find("`+", from)
      if not cs then break end
      if ce - cs + 1 == n then close_s, close_e = cs, ce break end
      from = ce + 1
    end
    if close_s and close_s > e + 1 then
      if each then each(s, e, close_s, close_e) end
      masked = blank(masked, s, close_e)
      at = close_e + 1
    else
      at = e + 1
    end
  end
  return masked
end

-- <br>, <br/>, <br />: a line break in a line that cannot hold one (a
-- description given as a push option, a cell of a form).
local BR = "<[bB][rR]%s*/?>"

---What a line is when its <br> tags are the line breaks they stand for: the
---pieces between them, none for a <br> that ends the line. One inside
---`code` is text. nil when the line has no break.
---@param line string
---@return string[]|nil
local function split_breaks(line)
  if not line:find(BR) then return nil end
  local masked = code_spans(line)
  local parts, at = {}, 1
  while true do
    local s, e = masked:find(BR, at)
    if not s then break end
    parts[#parts + 1] = line:sub(at, s - 1)
    at = e + 1
  end
  if #parts == 0 then return nil end
  local tail = line:sub(at)
  if tail:match("%S") then parts[#parts + 1] = tail end
  for i, part in ipairs(parts) do
    part = part:gsub("%s+$", "")
    -- The first piece keeps the line's indentation.
    if i > 1 then part = part:gsub("^%s+", "") end
    parts[i] = part
  end
  return parts
end

---What continues a list item or a quote starts under its text: the line's
---indentation, then the quote's marker or as many spaces as the item's.
---@param line string
---@return string
local function hang_of(line)
  local indent = line:match("^%s*")
  local body = line:sub(#indent + 1)
  local marker = body:match("^[-*+] ") or body:match("^%d+[.)] ") or ""
  return indent .. (body:match("^> ?") or string.rep(" ", cells(marker)))
end

---The lines of `text`, those with a <br> as the lines it breaks them into
---(what follows one in a list item or a quote hangs under its text). Fenced
---code and table rows keep theirs: there it is text, or the break inside a
---cell.
---@param text string|nil
---@return string[] lines
---@return table<integer, boolean> verbatim  the lines of fenced code, its fences included
local function source_lines(text)
  local lines, verbatim = {}, {}
  local fenced = false
  for _, line in ipairs(vim.split(text or "", "\r?\n")) do
    local fence = line:match("^%s*```") or line:match("^%s*~~~")
    if fence or fenced then
      if fence then fenced = not fenced end
      lines[#lines + 1] = line
      verbatim[#lines] = true
    else
      local parts = not line:match("^%s*|") and split_breaks(line) or nil
      if not parts then
        lines[#lines + 1] = line
      else
        local indent, own = parts[1]:match("^%s*"), hang_of(parts[1])
        local hang = own
        for i, part in ipairs(parts) do
          if part == "" then
            -- An empty row ends an item that began inside the line.
            hang = own
          elseif i > 1 then
            if part:match("^[-*+] ") or part:match("^%d+[.)] ") or part:match("^>") or part:match("^#+ ") then
              -- An item, a quote or a heading of its own ("- a<br>- b"):
              -- as deep as the line, and what follows hangs under it.
              part = indent .. part
              hang = hang_of(part)
            else
              part = hang .. part
            end
          end
          lines[#lines + 1] = part
        end
      end
    end
  end
  return lines, verbatim
end

---`text` with its <br> tags turned into the line breaks they stand for: what
---a float showing the text in full is given.
---@param text string|nil
---@return string[] lines
function M.breaks(text)
  return (source_lines(text))
end

---The inline markup of one line.
---@param text string
---@return { [1]: integer, [2]: integer, [3]: string }[] spans  { start, end (exclusive), group }, 0-based bytes
---@return { [1]: integer, [2]: integer }[] hidden  the markup's own characters
function M.inline(text)
  local spans, hidden = {}, {}
  local function span(from, to, group) -- 1-based, inclusive
    if to >= from then spans[#spans + 1] = { from - 1, to, group } end
  end
  local function hide(from, to)
    if to >= from then hidden[#hidden + 1] = { from - 1, to } end
  end
  local masked = text

  -- Escapes: the backslash goes, what it protects stays as it is.
  local at = 1
  while true do
    local s = masked:find("\\[%p]", at)
    if not s then break end
    hide(s, s)
    masked = blank(masked, s, s + 1)
    at = s + 2
  end

  -- `code`: nothing inside it is markup.
  masked = code_spans(masked, function(s, e, close_s, close_e)
    span(e + 1, close_s - 1, "ReviewMdCode")
    hide(s, e)
    hide(close_s, close_e)
  end)

  -- [text](url): the text stays, as a link.
  at = 1
  while true do
    local s, e, label, url = masked:find("%[([^%[%]]+)%]%(([^%s%)]*)%)", at)
    if not s then break end
    if masked:sub(s - 1, s - 1) ~= "!" and url ~= "" then
      span(s + 1, s + #label, "ReviewMdLink")
      hide(s, s)
      hide(s + 1 + #label, e)
      masked = blank(blank(masked, s, s), s + 1 + #label, e)
    else
      masked = blank(masked, s, e)
    end
    at = e + 1
  end

  -- A bare address.
  at = 1
  while true do
    local s, e = masked:find("https?://[^%s<>" .. MASK .. "]+", at)
    if not s then break end
    while e > s and masked:sub(e, e):match("[%.,;:!%?%)%]'\"]") do e = e - 1 end
    span(s, e, "ReviewMdUrl")
    masked = blank(masked, s, e)
    at = e + 1
  end

  local function mark(n, group)
    return function(open, close)
      span(open + n, close - 1, group)
      hide(open, open + n - 1)
      hide(close, close + n - 1)
    end
  end
  masked = pairs_of(masked, "**", false, mark(2, "ReviewMdStrong"))
  masked = pairs_of(masked, "__", true, mark(2, "ReviewMdStrong"))
  masked = pairs_of(masked, "~~", false, mark(2, "ReviewMdStrike"))
  masked = pairs_of(masked, "*", false, mark(1, "ReviewMdEmph"))
  pairs_of(masked, "_", true, mark(1, "ReviewMdEmph"))
  return spans, hidden
end

---@class ReviewMdMark
---@field row integer      0-based, among the rows returned with it
---@field s integer        byte column
---@field e integer        exclusive
---@field group string|nil highlight group
---@field conceal boolean|nil  the markup's own characters: hidden

---`text` (markdown) as rows of the panel: every row starts with `first` (the
---first one) or `rest`, and none is wider than `width` cells -- a line that
---is gets broken between words, and what continues a list item or a quote
---hangs under its text. A <br> breaks its line too, whatever the width.
---Fenced code and table rows are left as they are, as is a word wider than
---the row (a URL). Without `width` nothing is broken for being long.
---@param text string
---@param opts { width: integer|nil, first: string|nil, rest: string|nil }|nil
---@return string[] rows
---@return ReviewMdMark[] marks
function M.layout(text, opts)
  opts = opts or {}
  local width = opts.width
  local rest = opts.rest or ""
  local rows, marks = {}, {}

  local function prefix() return #rows == 0 and (opts.first or rest) or rest end

  local source, verbatim = source_lines(text)
  for i, line in ipairs(source) do
    if verbatim[i] then
      local pre = prefix()
      rows[#rows + 1] = pre .. line
      if #line > 0 then
        marks[#marks + 1] = { row = #rows - 1, s = #pre, e = #pre + #line, group = "ReviewMdCodeBlock" }
      end
    else
      local indent = line:match("^%s*")
      local body = line:sub(#indent + 1)
      local quote = body:match("^> ?")
      local marker = body:match("^[-*+] ") or body:match("^%d+[.)] ")
      local heading = body:match("^#+ ")
      local hang = indent .. (quote or string.rep(" ", cells(marker or "")))
      local table_row = body:sub(1, 1) == "|"

      -- The pieces of the line as they land in the rows: where each starts
      -- in the line (0-based) and in its row.
      local pieces = {}

      local pre = prefix()
      if not width or table_row or cells(pre .. line) <= width then
        rows[#rows + 1] = pre .. line
        pieces[1] = { row = #rows - 1, s = 0, e = #line, col = #pre }
      else
        local cur, fresh = pre .. indent, true
        local pending = {}
        local function flush()
          rows[#rows + 1] = cur
          for _, p in ipairs(pending) do
            p.row = #rows - 1
            pieces[#pieces + 1] = p
          end
          pending = {}
        end
        for s, word, e in body:gmatch("()(%S+)()") do
          if not fresh and cells(cur) + 1 + cells(word) > width then
            flush()
            cur, fresh = prefix() .. hang, true
          end
          if not fresh then cur = cur .. " " end
          pending[#pending + 1] = { s = #indent + s - 1, e = #indent + e - 1, col = #cur }
          cur = cur .. word
          fresh = false
        end
        flush()
      end

      -- A stretch of the line, as stretches of its rows.
      local function put(from, to, group, conceal)
        local per_row = {}
        for _, p in ipairs(pieces) do
          if p.s < to and p.e > from then
            local a = p.col + math.max(from - p.s, 0)
            local b = p.col + math.min(to, p.e) - p.s
            local r = per_row[p.row]
            if not r then
              per_row[p.row] = { a, b }
            else
              r[1], r[2] = math.min(r[1], a), math.max(r[2], b)
            end
          end
        end
        for row, r in pairs(per_row) do
          marks[#marks + 1] = { row = row, s = r[1], e = r[2], group = group, conceal = conceal }
        end
      end

      if heading then
        put(#indent, #line, "ReviewMdHeading")
      elseif marker then
        put(#indent, #indent + #marker - 1, "ReviewMdList")
      elseif quote then
        put(#indent, #indent + 1, "ReviewMdQuote")
      end
      local spans, hidden = M.inline(line)
      for _, sp in ipairs(spans) do put(sp[1], sp[2], sp[3]) end
      for _, h in ipairs(hidden) do put(h[1], h[2], nil, true) end
    end
  end
  return rows, marks
end

return M
