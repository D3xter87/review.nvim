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
-- Files are left out whole or not at all (excluded by glob, binary, over the
-- size budget, or not ticked in the file picker -- review.ui.file_select),
-- and every one left out is reported.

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

---One file of the diff.
---@class ReviewAiDiffEntry
---@field path string
---@field status string   "added"|"deleted"|"modified"
---@field kind string     "text": reviewed unless left out; "excluded": matches
---                       `ai.exclude`, has text all the same; "binary" and
---                       "empty" (a mode change): nothing to send
---@field text string|nil  the numbered section ("text" and "excluded")
---@field bytes integer    size of `text`

---@class ReviewAiDiff
---@field text string                 the numbered diff of the files that are in
---@field files string[]              their paths
---@field skipped { path: string, reason: string }[]  files left out, and why
---@field bytes integer               size of `text`

M.NOT_SELECTED = "not selected"

---Splits raw `git diff` output into its files, each rendered in the
---numbered form. Pure: the tests call it with a diff of their own.
---@param raw string
---@param opts { exclude: string[]|nil }|nil
---@return ReviewAiDiffEntry[]
function M.parse(raw, opts)
  opts = opts or {}
  local excluded = M.excluder(opts.exclude)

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

  local entries = {}
  for _, section in ipairs(sections) do
    -- A trailing "" is the split's remainder after the last newline, not a
    -- context line.
    if section[#section] == "" then section[#section] = nil end
    local path = section_path(section) or "?"
    local status, binary = section_kind(section)
    local entry = { path = path, status = status, bytes = 0 }
    if binary then
      entry.kind = excluded(path) and "excluded" or "binary"
    else
      entry.text = render_section(section, path, status)
      entry.bytes = entry.text and #entry.text or 0
      entry.kind = excluded(path) and "excluded" or (entry.text and "text" or "empty")
    end
    entries[#entries + 1] = entry
  end
  return entries
end

---Can this file be sent at all? One with no text (binary, a mode change)
---cannot, whatever is ticked.
---@param entry ReviewAiDiffEntry
---@return boolean
function M.selectable(entry)
  return entry.text ~= nil
end

---The files reviewed when nobody chose: every text file `ai.exclude` does
---not name.
---@param entries ReviewAiDiffEntry[]
---@return table<string, boolean>
function M.default_selection(entries)
  local selected = {}
  for _, entry in ipairs(entries) do
    if entry.kind == "text" then selected[entry.path] = true end
  end
  return selected
end

---Size of the diff text the files in `selected` (default: the ones reviewed
---when nobody chose) make together -- the number `max_bytes` is compared
---with. The file picker, the check before a run and the run itself all
---count with this, so "fits" means the same everywhere.
---@param entries ReviewAiDiffEntry[]
---@param selected table<string, boolean>|nil
---@return integer bytes, integer files
function M.size(entries, selected)
  selected = selected or M.default_selection(entries)
  local bytes, files = 0, 0
  for _, entry in ipairs(entries) do
    if entry.text and selected[entry.path] then
      bytes = bytes + entry.bytes + (files > 0 and 2 or 0)
      files = files + 1
    end
  end
  return bytes, files
end

---The directory whose files were all left unticked, as far up as that
---holds: "a/b" for "a/b/c.lua" when something under "a" is reviewed and
---nothing under "a/b" is. nil for a file at the top.
local function unselected_dir(path, reviewed_under)
  local dir, found = path, nil
  while true do
    dir = dir:match("^(.*)/[^/]*$")
    if not dir or reviewed_under[dir] then break end
    found = dir
  end
  return found
end

---Puts the files together: the ones that are in, as one text, and the ones
---left out, with the reason.
---
---Without `selected` the files reviewed are the text files `ai.exclude`
---does not name, as many as fit `max_bytes` (in the diff's order; a file
---that does not fit is left out whole). With `selected` they are the ticked
---ones -- a file `ai.exclude` names included, when it is ticked -- and an
---unticked text file is left out as "not selected". A directory none of
---whose files was ticked is reported in one row.
---@param entries ReviewAiDiffEntry[]
---@param opts { max_bytes: integer|nil, selected: table<string, boolean>|nil }|nil
---@return ReviewAiDiff
function M.assemble(entries, opts)
  opts = opts or {}
  local chosen = opts.selected
  local selected = chosen or M.default_selection(entries)
  local budget = tonumber(opts.max_bytes) or math.huge
  if budget <= 0 then budget = math.huge end

  local parts, files, skipped, used = {}, {}, {}, 0
  local unselected = {}
  for _, entry in ipairs(entries) do
    local path = entry.path
    if entry.kind == "binary" then
      skipped[#skipped + 1] = { path = path, reason = "binary" }
    elseif entry.text and selected[path] then
      if used + entry.bytes > budget then
        skipped[#skipped + 1] = {
          path = path,
          reason = string.format("over the size limit (%d KB of diff, ai.max_diff_bytes)",
            math.ceil(entry.bytes / 1024)),
        }
      else
        used = used + entry.bytes + 2
        parts[#parts + 1] = entry.text
        files[#files + 1] = path
      end
    elseif entry.kind == "excluded" then
      skipped[#skipped + 1] = { path = path, reason = "excluded (ai.exclude)" }
    elseif entry.kind == "text" then
      local row = { path = path, reason = M.NOT_SELECTED }
      skipped[#skipped + 1] = row
      unselected[#unselected + 1] = row
    end
  end

  if #unselected > 1 then
    -- Directories that have a reviewed file somewhere below them.
    local reviewed_under = {}
    for _, path in ipairs(files) do
      local dir = path
      while true do
        dir = dir:match("^(.*)/[^/]*$")
        if not dir or reviewed_under[dir] then break end
        reviewed_under[dir] = true
      end
    end
    local groups = {}
    for _, row in ipairs(unselected) do
      local dir = unselected_dir(row.path, reviewed_under)
      if dir then
        groups[dir] = groups[dir] or { rows = {} }
        table.insert(groups[dir].rows, row)
        row.dir = dir
      end
    end
    local folded, seen = {}, {}
    for _, row in ipairs(skipped) do
      local group = row.dir and groups[row.dir]
      if group and #group.rows > 1 then
        if not seen[row.dir] then
          seen[row.dir] = true
          folded[#folded + 1] = {
            path = row.dir .. "/",
            reason = string.format("%s (%d files)", M.NOT_SELECTED, #group.rows),
          }
        end
      else
        row.dir = nil
        folded[#folded + 1] = row
      end
    end
    skipped = folded
  end

  local text = table.concat(parts, "\n\n")
  return { text = text, files = files, skipped = skipped, bytes = #text }
end

---`parse` and `assemble` in one: the diff as it is reviewed when nobody
---chose the files.
---@param raw string
---@param opts { exclude: string[]|nil, max_bytes: integer|nil, selected: table<string, boolean>|nil }|nil
---@return ReviewAiDiff
function M.build(raw, opts)
  return M.assemble(M.parse(raw, opts), opts)
end

---Runs the diff in `repo` and hands its files to `cb` (on the main loop).
---@param repo string
---@param base_sha string
---@param head_sha string
---@param opts { exclude: string[]|nil }|nil
---@param cb fun(entries: ReviewAiDiffEntry[]|nil, err: string|nil)
function M.entries(repo, base_sha, head_sha, opts, cb)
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
      cb(M.parse(res.stdout or "", opts))
    end)
  end)
  if not ok then cb(nil, "git diff failed: " .. tostring(err)) end
end

---Runs the diff in `repo` and hands the numbered form to `cb` (on the main
---loop).
---@param repo string
---@param base_sha string
---@param head_sha string
---@param opts { exclude: string[]|nil, max_bytes: integer|nil, selected: table<string, boolean>|nil }|nil
---@param cb fun(diff: ReviewAiDiff|nil, err: string|nil)
function M.collect(repo, base_sha, head_sha, opts, cb)
  M.entries(repo, base_sha, head_sha, opts, function(entries, err)
    if not entries then return cb(nil, err) end
    cb(M.assemble(entries, opts))
  end)
end

return M
