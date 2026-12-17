-- The MR's diff as an AI review reads it.
--
-- `git diff base...head` (the range diffview shows and review.util.hunks
-- parses), one section per file, every line carrying ONE line number:
--
--   === lua/foo.lua (modified)
--   @@ -10,4 +10,5 @@ local function bar()
--          10   local x = 1
--      old 11 - return x
--          11 + local y = 2
--          12 + return x + y
--
-- the new file's for added and unchanged lines, the old file's -- marked
-- "old" -- for removed ones. So a remark names its line by reading a number
-- off the line itself: no counting from a hunk header, and no second column
-- to pick the wrong number from. They are the numbers review.util.hunks
-- validates against.
--
-- `--no-renames` on purpose: hunks diffs one path at a time, where a renamed
-- file is a whole new file. With renames followed, the model would see
-- context lines that hunks holds for added ones.
--
-- Files are left out whole or not at all (excluded by glob, binary, or over
-- the size budget), and every one left out is reported.

local M = {}

---Compiles the exclude globs. A glob without "/" is matched against the
---file name, any other against the whole path.
---@param globs string[]|nil
---@return fun(path: string): boolean
function M.excluder(globs)
  local by_name, by_path = {}, {}
  for _, glob in ipairs(globs or {}) do
    if type(glob) == "string" and glob ~= "" then
      local ok, pattern = pcall(vim.glob.to_lpeg, glob)
      if ok and pattern then
        table.insert(glob:find("/", 1, true) and by_path or by_name, pattern)
      end
    end
  end
  return function(path)
    local name = path:match("[^/]+$") or path
    for _, pattern in ipairs(by_name) do
      if pattern:match(name) then return true end
    end
    for _, pattern in ipairs(by_path) do
      if pattern:match(path) then return true end
    end
    return false
  end
end

---The path of one file section. With --no-renames both sides name the same
---file, so the header alone ("diff --git a/X b/X") gives it even when there
---are no ---/+++ lines (binary files, mode changes).
---@param section string[]
---@return string|nil
local function section_path(section)
  for _, line in ipairs(section) do
    local new = line:match("^%+%+%+ b/(.+)$")
    if new then return new end
    if line:match("^@@ ") then break end
  end
  for _, line in ipairs(section) do
    local old = line:match("^%-%-%- a/(.+)$")
    if old then return old end
    if line:match("^@@ ") then break end
  end
  local rest = section[1] and section[1]:match("^diff %-%-git (.+)$")
  if not rest then return nil end
  local len = (#rest - 5) / 2
  if len >= 1 and len == math.floor(len) and rest:sub(1, 2) == "a/" then
    return rest:sub(3, 2 + len)
  end
  return rest:match("^a/(.-) b/")
end

---@param section string[]
---@return string status  "added"|"deleted"|"modified"
---@return boolean binary
local function section_kind(section)
  local status, binary = "modified", false
  for _, line in ipairs(section) do
    if line:match("^@@ ") then break end
    if line:match("^new file mode") then status = "added" end
    if line:match("^deleted file mode") then status = "deleted" end
    if line:match("^Binary files ") or line:match("^GIT binary patch") then binary = true end
  end
  return status, binary
end

---One file section, numbered. nil when it has no hunks (a mode change).
---@param section string[]
---@param path string
---@param status string
---@return string|nil
local function render_section(section, path, status)
  local out = { string.format("=== %s (%s)", path, status) }
  local old_ln, new_ln, in_hunk, hunks = 0, 0, false, 0
  for _, line in ipairs(section) do
    local os_, ns = line:match("^@@ %-(%d+),?%d* %+(%d+),?%d* @@")
    if os_ then
      in_hunk = true
      hunks = hunks + 1
      old_ln, new_ln = tonumber(os_), tonumber(ns)
      out[#out + 1] = line
    elseif in_hunk then
      local c = line:sub(1, 1)
      local text = line:sub(2)
      if c == "+" then
        out[#out + 1] = string.format("    %6d + %s", new_ln, text)
        new_ln = new_ln + 1
      elseif c == "-" then
        out[#out + 1] = string.format("old %6d - %s", old_ln, text)
        old_ln = old_ln + 1
      elseif c == " " then
        out[#out + 1] = string.format("    %6d   %s", new_ln, text)
        old_ln = old_ln + 1
        new_ln = new_ln + 1
      elseif c == "\\" then
        out[#out + 1] = string.format("    %6s   %s", "", line)
      else
        in_hunk = false
      end
    end
  end
  if hunks == 0 then return nil end
  return table.concat(out, "\n")
end

---@class ReviewAiDiff
---@field text string                 the numbered diff of the files that are in
---@field files string[]              their paths
---@field skipped { path: string, reason: string }[]  files left out, and why
---@field bytes integer               size of `text`

---Splits raw `git diff` output into the numbered form. Pure: the tests call
---it with a diff of their own.
---@param raw string
---@param opts { exclude: string[]|nil, max_bytes: integer|nil }|nil
---@return ReviewAiDiff
function M.build(raw, opts)
  opts = opts or {}
  local excluded = M.excluder(opts.exclude)
  local budget = tonumber(opts.max_bytes) or math.huge
  if budget <= 0 then budget = math.huge end

  local sections, cur = {}, nil
  for _, line in ipairs(vim.split(raw or "", "\n", { plain = true })) do
    line = line:gsub("\r$", "")
    if line:match("^diff %-%-git ") then
      cur = { line }
      sections[#sections + 1] = cur
    elseif cur then
      cur[#cur + 1] = line
    end
  end

  local parts, files, skipped, used = {}, {}, {}, 0
  for _, section in ipairs(sections) do
    -- A trailing "" is the split's remainder after the last newline, not a
    -- context line.
    if section[#section] == "" then section[#section] = nil end
    local path = section_path(section) or "?"
    local status, binary = section_kind(section)
    if excluded(path) then
      skipped[#skipped + 1] = { path = path, reason = "excluded (ai.exclude)" }
    elseif binary then
      skipped[#skipped + 1] = { path = path, reason = "binary" }
    else
      local text = render_section(section, path, status)
      if text then
        if used + #text > budget then
          skipped[#skipped + 1] = {
            path = path,
            reason = string.format("over the size limit (%d KB of diff, ai.max_diff_bytes)",
              math.ceil(#text / 1024)),
          }
        else
          used = used + #text + 2
          parts[#parts + 1] = text
          files[#files + 1] = path
        end
      end
    end
  end

  local text = table.concat(parts, "\n\n")
  return { text = text, files = files, skipped = skipped, bytes = #text }
end

---Runs the diff in `repo` and hands the numbered form to `cb` (on the main
---loop).
---@param repo string
---@param base_sha string
---@param head_sha string
---@param opts { exclude: string[]|nil, max_bytes: integer|nil }|nil
---@param cb fun(diff: ReviewAiDiff|nil, err: string|nil)
function M.collect(repo, base_sha, head_sha, opts, cb)
  local argv = {
    "git", "-C", repo, "-c", "core.quotepath=off",
    "diff", "--no-color", "--no-ext-diff", "--no-renames",
    base_sha .. "..." .. head_sha,
  }
  local ok, err = pcall(vim.system, argv, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        local msg = vim.trim(res.stderr or "")
        return cb(nil, "git diff failed" .. (msg ~= "" and (": " .. msg) or ""))
      end
      cb(M.build(res.stdout or "", opts))
    end)
  end)
  if not ok then cb(nil, "git diff failed: " .. tostring(err)) end
end

return M
