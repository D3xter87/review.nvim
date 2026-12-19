-- Where the private summaries of AI reviews live.
--
--   stdpath("state")/review/ai/<host>/<project...>/<iid>-<head_sha>.md
--
-- A summary is for the reviewer alone and is never sent to the forge, so
-- unlike the pending notes it has nowhere else to survive a restart. One
-- file per MR head: markdown, with a small header saying which MR it is
-- about -- enough to ask the forge, later and from any directory, whether
-- that MR is still open.
--
-- Files go away when their MR does:
--   * at once, when the MR is merged or closed through the plugin, or a
--     session opens on an MR that already is (M.forget);
--   * by M.sweep, at most once a day: every stored MR is asked for its
--     state, so a merge or close done by someone else is noticed without
--     the MR ever being opened here again;
--   * by age (`ai.summary_max_age_days`), only for an MR whose state can no
--     longer be asked for -- no access, project gone, host unreachable.

local M = {}

local SWEEP_EVERY_S = 24 * 60 * 60
local STAMP = ".last-sweep"

-- Header keys, in the order they are written.
local KEYS = {
  "provider", "host", "project", "scheme", "iid", "head_sha", "base_sha",
  "ai_provider", "model", "created", "notes_created", "suggestions", "replies_created",
  "notes_failed", "not_anchored", "threads_read", "tokens_in", "tokens_out",
  "tokens_cached", "cost_usd", "prompt_bytes", "note_ids",
}

---@class ReviewAiDoc
---@field meta table<string, string>  the header (all values are strings)
---@field body string                 markdown
---@field path string|nil             where it was read from / written to

---@return string
function M.dir()
  return vim.fs.joinpath(vim.fn.stdpath("state"), "review", "ai")
end

local function segment(s)
  s = tostring(s or ""):gsub("[^%w%.%-_]", "_")
  if s == "" or s == "." or s == ".." then s = "_" end
  return s
end

---Directory of one project's summaries.
---@param host string
---@param project string  "group/sub/repo" / "owner/repo"
---@return string
local function project_dir(host, project)
  local parts = { M.dir(), segment(host) }
  for part in tostring(project or ""):gmatch("[^/]+") do
    parts[#parts + 1] = segment(part)
  end
  return vim.fs.joinpath(unpack(parts))
end

---@param dir string
---@param iid any
---@return string[]
local function files_of(dir, iid)
  local out = {}
  local prefix = segment(iid) .. "-"
  local handle = vim.uv.fs_scandir(dir)
  while handle do
    local name, kind = vim.uv.fs_scandir_next(handle)
    if not name then break end
    if kind ~= "directory" and name:sub(1, #prefix) == prefix and name:match("%.md$") then
      out[#out + 1] = vim.fs.joinpath(dir, name)
    end
  end
  return out
end

---@param path string
---@return ReviewAiDoc|nil
function M.read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local text = f:read("*a") or ""
  f:close()
  text = text:gsub("\r\n", "\n")
  local header, body = text:match("^%-%-%-\n(.-)\n%-%-%-\n?(.*)$")
  if not header then return nil end
  local meta = {}
  for line in header:gmatch("[^\n]+") do
    local key, val = line:match("^([%w_]+):%s?(.*)$")
    if key then meta[key] = val end
  end
  if not meta.host or not meta.project or not meta.iid then return nil end
  return { meta = meta, body = (body:gsub("^\n+", ""):gsub("\n+$", "")), path = path }
end

---Writes `doc` and drops the MR's summaries of other heads: one MR, one
---summary.
---@param doc ReviewAiDoc
---@return boolean ok, string|nil err
function M.save(doc)
  local meta = doc.meta
  local dir = project_dir(meta.host, meta.project)
  if vim.fn.mkdir(dir, "p") == 0 and vim.fn.isdirectory(dir) == 0 then
    return false, "cannot create " .. dir
  end
  local path = vim.fs.joinpath(dir, string.format("%s-%s.md", segment(meta.iid), segment(meta.head_sha)))
  local lines = { "---" }
  for _, key in ipairs(KEYS) do
    local val = meta[key]
    if val ~= nil and tostring(val) ~= "" then
      lines[#lines + 1] = key .. ": " .. tostring(val):gsub("[\r\n]+", " ")
    end
  end
  lines[#lines + 1] = "---"
  lines[#lines + 1] = ""
  lines[#lines + 1] = doc.body or ""
  local f, err = io.open(path, "wb")
  if not f then return false, err end
  f:write(table.concat(lines, "\n"))
  f:write("\n")
  f:close()
  for _, other in ipairs(files_of(dir, meta.iid)) do
    if vim.fs.normalize(other) ~= vim.fs.normalize(path) then os.remove(other) end
  end
  doc.path = path
  return true
end

---The MR's summary: the one written for `head_sha`, else the newest there is
---(its header says which head it is about).
---@param host string
---@param project string
---@param iid any
---@param head_sha string|nil
---@return ReviewAiDoc|nil
function M.load(host, project, iid, head_sha)
  local best, best_mtime
  for _, path in ipairs(files_of(project_dir(host, project), iid)) do
    local doc = M.read(path)
    if doc then
      if head_sha and doc.meta.head_sha == head_sha then return doc end
      local stat = vim.uv.fs_stat(path)
      local mtime = stat and stat.mtime.sec or 0
      if not best or mtime > best_mtime then best, best_mtime = doc, mtime end
    end
  end
  return best
end

---Removes directories this left empty, up to (not including) the root.
local function prune(dir)
  local root = vim.fs.normalize(M.dir())
  dir = vim.fs.normalize(dir)
  while #dir > #root and dir:sub(1, #root) == root do
    if not vim.uv.fs_rmdir(dir) then break end
    dir = vim.fs.dirname(dir)
  end
end

---Deletes every summary of the MR. For an MR that was merged or closed.
---@param host string|nil
---@param project string|nil
---@param iid any
---@return integer removed
function M.forget(host, project, iid)
  if not host or not project or iid == nil then return 0 end
  local dir = project_dir(host, project)
  local removed = 0
  for _, path in ipairs(files_of(dir, iid)) do
    if os.remove(path) then removed = removed + 1 end
  end
  if removed > 0 then prune(dir) end
  return removed
end

-- ---------------------------------------------------------------- sweep

---Every stored MR: { meta, paths, mtime (newest) }.
---@return table[]
local function stored_mrs()
  local root = M.dir()
  local by_key, list = {}, {}
  local found = vim.fs.find(function(name) return name:match("%.md$") ~= nil end,
    { path = root, type = "file", limit = math.huge })
  for _, path in ipairs(found) do
    local doc = M.read(path)
    if doc then
      local key = table.concat({ doc.meta.host, doc.meta.project, doc.meta.iid }, "\n")
      local entry = by_key[key]
      if not entry then
        entry = { meta = doc.meta, paths = {}, mtime = 0 }
        by_key[key] = entry
        list[#list + 1] = entry
      end
      entry.paths[#entry.paths + 1] = path
      local stat = vim.uv.fs_stat(path)
      entry.mtime = math.max(entry.mtime, stat and stat.mtime.sec or 0)
    end
  end
  return list
end

---Asks the forge for the MR's state. cb("opened"|"merged"|"closed"|nil):
---nil = it could not be asked.
---@param meta table
---@param cb fun(state: string|nil)
local function default_state_of(meta, cb)
  local cfg = require("review.config").get()
  local ok, provider = pcall(require("review.providers").get, meta.provider)
  if not ok or type(provider) ~= "table" then return cb(nil) end
  local built, remote = pcall(provider.build_remote,
    { host = meta.host, path = meta.project, scheme = meta.scheme }, cfg)
  if not built or not remote then return cb(nil) end
  local asked = pcall(provider.fetch_mr_details, remote, meta.iid, function(mr)
    cb(type(mr) == "table" and mr.state or nil)
  end)
  if not asked then cb(nil) end
end

local sweeping = false

---Looks at every stored summary and deletes those whose MR is merged or
---closed -- and, past `ai.summary_max_age_days`, those whose MR cannot be
---asked about. At most once a day unless `opts.force`. Asynchronous, one MR
---at a time.
---@param opts { force: boolean|nil, state_of: (fun(meta: table, cb: fun(state: string|nil)))|nil, on_done: (fun(removed: integer))|nil }|nil
function M.sweep(opts)
  opts = opts or {}
  local done = opts.on_done or function() end
  local root = M.dir()
  if sweeping or vim.fn.isdirectory(root) == 0 then return done(0) end

  local stamp = vim.fs.joinpath(root, STAMP)
  local now = os.time()
  if not opts.force then
    local stat = vim.uv.fs_stat(stamp)
    if stat and now - stat.mtime.sec < SWEEP_EVERY_S then return done(0) end
  end
  -- Stamp first: a second Neovim starting now finds the sweep taken.
  local f = io.open(stamp, "wb")
  if f then
    f:write(tostring(now))
    f:close()
  end

  local ai_cfg = require("review.config").get().ai or {}
  local max_age_days = tonumber(ai_cfg.summary_max_age_days) or 30
  local state_of = opts.state_of or default_state_of
  local queue = stored_mrs()
  local removed = 0
  sweeping = true

  local function drop(entry)
    for _, path in ipairs(entry.paths) do
      if os.remove(path) then removed = removed + 1 end
    end
    if entry.paths[1] then prune(vim.fs.dirname(entry.paths[1])) end
  end

  local function step(i)
    local entry = queue[i]
    if not entry then
      sweeping = false
      return done(removed)
    end
    local answered = false
    state_of(entry.meta, function(state)
      if answered then return end
      answered = true
      vim.schedule(function()
        if state == "merged" or state == "closed" then
          drop(entry)
        elseif state == nil and max_age_days > 0
            and now - entry.mtime > max_age_days * 24 * 60 * 60 then
          drop(entry)
        end
        step(i + 1)
      end)
    end)
  end
  step(1)
end

return M
