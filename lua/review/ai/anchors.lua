-- Turns what an AI review said about "path, side, line" into something the
-- forge will take: a position built the way the manual `c` / `s` actions
-- build theirs, or a reason why there is none.
--
-- A model's line numbers are a claim, not a fact. Each one is checked against
-- review.util.hunks -- the same parse of `base...head` the manual actions
-- trust -- and a remark whose line is not in the diff is not sent anywhere: it
-- ends up in the private summary, with the reason.

local M = {}

local hunks = require("review.util.hunks")

---JSON null arrives as vim.NIL, which is truthy.
local function value(v)
  if v == vim.NIL then return nil end
  return v
end

local function line_number(v)
  v = value(v)
  if type(v) ~= "number" or v < 1 or v ~= math.floor(v) then return nil end
  return v
end

---The path as the diff names it: no "a/" / "b/" prefix a model may copy
---from habit, forward slashes.
---@param path any
---@return string|nil
local function clean_path(path)
  if type(path) ~= "string" then return nil end
  path = vim.trim(path):gsub("\\", "/")
  if path == "" then return nil end
  return path
end

---@class ReviewAiAnchored
---@field body string          the note's text, suggestion fence included
---@field position table       provider.build_position result
---@field path string
---@field line integer
---@field suggestion boolean

---@param ctx table   ReviewCtx (provider, mr)
---@param repo string|nil  the session's repository
---@param item table  one entry of the answer's `comments`
---@return ReviewAiAnchored|nil, string|nil reason
function M.resolve(ctx, repo, item)
  if type(item) ~= "table" then return nil, "not a comment" end
  local mr = ctx.mr
  local base, head = mr.base_sha, mr.head_sha

  local body = value(item.body)
  body = type(body) == "string" and vim.trim(body) or ""
  local suggestion = value(item.suggestion)
  if type(suggestion) ~= "string" then suggestion = nil end
  if body == "" and not suggestion then return nil, "empty comment" end

  local path = clean_path(item.path)
  if not path then return nil, "no file" end
  local side = value(item.side) == "old" and "old" or "new"
  local line = line_number(item.line)
  if not line then return nil, "no line" end

  if #hunks.ranges(base, head, path, side, repo) == 0 then
    -- "b/lua/x.lua": try once without the prefix before giving up.
    local stripped = path:match("^[ab]/(.+)$")
    if stripped and #hunks.ranges(base, head, stripped, side, repo) > 0 then
      path = stripped
    else
      return nil, "file is not part of the diff"
    end
  end

  if not suggestion then
    local anchor = hunks.pos(base, head, path, side, line, repo)
    if not anchor then
      return nil, string.format("%s line %d is not part of the diff", side, line)
    end
    return {
      body = body,
      path = path,
      line = line,
      suggestion = false,
      position = ctx.provider.build_position(mr, {
        new_path = path, old_path = path,
        side = side,
        new_line = anchor.new_line,
        old_line = anchor.old_line,
      }),
    }
  end

  -- A suggestion replaces NEW-side lines, all of them inside one hunk.
  if side ~= "new" then return nil, "a suggestion can only replace new-side lines" end
  local start_line = line_number(item.start_line) or line
  if start_line > line then start_line, line = line, start_line end
  local in_one_hunk = false
  for _, range in ipairs(hunks.ranges(base, head, path, "new", repo)) do
    if range.start <= start_line and range["end"] >= line then
      in_one_hunk = true
      break
    end
  end
  local start_anchor = hunks.pos(base, head, path, "new", start_line, repo)
  local end_anchor = hunks.pos(base, head, path, "new", line, repo)
  if not in_one_hunk or not start_anchor or not end_anchor then
    return nil, string.format("lines %d-%d are not inside one hunk of the diff", start_line, line)
  end

  local replacement = suggestion:gsub("\r\n", "\n"):gsub("\n$", "")
  local lines = replacement == "" and {} or vim.split(replacement, "\n", { plain = true })
  local fence = ctx.provider.format_suggestion(lines, line - start_line)
  return {
    body = body ~= "" and (body .. "\n\n" .. fence) or fence,
    path = path,
    line = line,
    suggestion = true,
    position = ctx.provider.build_position(mr, {
      new_path = path, old_path = path,
      side = "new",
      new_line = line, old_line = end_anchor.old_line,
      start_line = start_line, start_old_line = start_anchor.old_line,
    }),
  }
end

---How a remark that found no line reads in the private summary.
---@param item table
---@param reason string
---@return string[]
function M.describe(item, reason)
  local path = type(item) == "table" and value(item.path) or nil
  local line = type(item) == "table" and value(item.line) or nil
  local where = (type(path) == "string" and path ~= "") and path or "?"
  if type(line) == "number" then where = where .. ":" .. tostring(line) end
  local out = { string.format("- `%s` (%s)", where, reason) }
  local body = type(item) == "table" and value(item.body) or nil
  if type(body) == "string" and vim.trim(body) ~= "" then
    for _, l in ipairs(vim.split(vim.trim(body), "\n", { plain = true })) do
      out[#out + 1] = "  " .. l
    end
  end
  local suggestion = type(item) == "table" and value(item.suggestion) or nil
  if type(suggestion) == "string" and suggestion ~= "" then
    out[#out + 1] = "  ```"
    for _, l in ipairs(vim.split((suggestion:gsub("\n$", "")), "\n", { plain = true })) do
      out[#out + 1] = "  " .. l
    end
    out[#out + 1] = "  ```"
  end
  return out
end

return M
