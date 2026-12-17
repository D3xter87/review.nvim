-- What the model has written so far, while it is still writing.
--
-- The answer arrives as JSON text, a few characters at a time. `M.complete`
-- closes such a text wherever it was cut off, so it decodes; `M.digest` turns
-- it into what the AI panel shows while a review runs: how many remarks there
-- are already, and the tail of the text being written at this moment.
--
-- Nothing here is used for the result -- that is read from the finished
-- answer. This is the progress display only, so it errs on the side of
-- showing less: a value that is not complete yet is left out.

local M = {}

local QUOTE, BACKSLASH = 34, 92
local LBRACE, RBRACE, LBRACKET, RBRACKET = 123, 125, 91, 93
local COMMA, COLON = 44, 58

---Closes a JSON text cut off at any point.
---@param partial string
---@return string|nil json   decodable text, nil when there is nothing yet
---@return string|nil current  the raw (still escaped) text of the string
---  value that was being written at the cut, without its quotes
function M.complete(partial)
  if type(partial) ~= "string" or partial == "" then return nil end
  local stack = {}         -- open containers: LBRACE / LBRACKET
  local expect_key = {}    -- per open object: is the next string a key?
  local in_string, escaped, is_key = false, false, false
  local string_start = 0
  -- The last position after which the text, with its containers closed, is
  -- valid: the end of a complete value, or an opening bracket.
  local safe = 0

  for i = 1, #partial do
    local c = partial:byte(i)
    if in_string then
      if escaped then
        escaped = false
      elseif c == BACKSLASH then
        escaped = true
      elseif c == QUOTE then
        in_string = false
        if not is_key then safe = i end
      end
    elseif c == QUOTE then
      in_string = true
      string_start = i + 1
      is_key = stack[#stack] == LBRACE and expect_key[#stack] == true
    elseif c == LBRACE or c == LBRACKET then
      stack[#stack + 1] = c
      expect_key[#stack] = c == LBRACE
      safe = i
    elseif c == RBRACE or c == RBRACKET then
      if #stack == 0 then return nil end
      expect_key[#stack] = nil
      stack[#stack] = nil
      safe = i
    elseif c == COMMA then
      -- What stands before a comma is a complete value (a number or a
      -- literal has no other end mark).
      safe = i - 1
      if stack[#stack] == LBRACE then expect_key[#stack] = true end
    elseif c == COLON then
      expect_key[#stack] = false
    end
  end
  if #stack == 0 and safe == 0 then return nil end

  local text, current
  if in_string and not is_key then
    current = partial:sub(string_start)
    -- An escape cut in the middle: a lone backslash, \u with fewer than
    -- four hex digits, or the first half of a surrogate pair.
    current = current:gsub("\\u%x?%x?%x?$", "")
    local slashes = #(current:match("\\*$") or "")
    if slashes % 2 == 1 then current = current:sub(1, -2) end
    current = current:gsub("\\u[dD][89aAbB]%x%x$", "")
    text = partial:sub(1, string_start - 1) .. current .. '"'
  else
    text = partial:sub(1, safe)
  end
  local closers = {}
  for i = #stack, 1, -1 do
    closers[#closers + 1] = stack[i] == LBRACE and "}" or "]"
  end
  return text .. table.concat(closers), current
end

local function list(value)
  return type(value) == "table" and vim.islist(value) and value or {}
end

local function text_of(value)
  return type(value) == "string" and value or ""
end

---@class ReviewAiDigest
---@field summary_chars integer
---@field comments { path: string, line: any, body: string, suggestion: boolean }[]
---@field replies { thread: string, body: string }[]
---@field questions string[]
---@field writing string   the text being written right now ("" between values)

---@param partial string  the answer's JSON so far
---@return ReviewAiDigest|nil
function M.digest(partial)
  local json, current = M.complete(partial)
  if not json then return nil end
  local ok, answer = pcall(vim.json.decode, json)
  if not ok or type(answer) ~= "table" then return nil end

  local out = {
    summary_chars = vim.fn.strchars(text_of(answer.summary)),
    comments = {},
    replies = {},
    questions = {},
    writing = "",
  }
  for _, c in ipairs(list(answer.comments)) do
    if type(c) == "table" then
      out.comments[#out.comments + 1] = {
        path = text_of(c.path),
        line = type(c.line) == "number" and c.line or nil,
        body = text_of(c.body),
        suggestion = type(c.suggestion) == "string",
      }
    end
  end
  for _, r in ipairs(list(answer.replies)) do
    if type(r) == "table" then
      out.replies[#out.replies + 1] = { thread = text_of(r.thread), body = text_of(r.body) }
    end
  end
  for _, q in ipairs(list(answer.questions)) do
    if type(q) == "string" then out.questions[#out.questions + 1] = q end
  end
  if current and current ~= "" then
    local dok, decoded = pcall(vim.json.decode, '"' .. current .. '"')
    if dok and type(decoded) == "string" then out.writing = decoded end
  end
  return out
end

return M
