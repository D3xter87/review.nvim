-- How a branch stands against the one it would merge into, the way the forge
-- sees it: commits ahead / behind, the diffstat it brings, and whether the
-- merge would conflict. Used by :ReviewCreate (before the MR exists) and by
-- the Info panel (how far an open MR has fallen behind its target).

local M = {}

local git = require("review.git.rebase")

---" 7 files changed, 120 insertions(+), 34 deletions(-)" -> 7, 120, 34;
---empty output (no changes) -> 0, 0, 0. Exposed for tests.
---@param stdout string|nil
---@return integer files, integer insertions, integer deletions
function M._parse_shortstat(stdout)
  local s = stdout or ""
  return tonumber(s:match("(%d+) files? changed")) or 0,
    tonumber(s:match("(%d+) insertions?%(%+%)")) or 0,
    tonumber(s:match("(%d+) deletions?%(%-%)")) or 0
end

---@class ReviewDivergence
---@field ahead integer|nil      commits `source` brings
---@field behind integer|nil     commits of `target` that `source` lacks
---@field files integer|nil
---@field ins integer|nil
---@field del integer|nil
---@field conflicts boolean|nil  true: the merge would conflict, false: it
---  merges cleanly, nil: unknown (git before 2.38)
---@field fetch_failed boolean|nil  the counts are against stale remote refs

---Counts what `source` brings into `target` (any revs git resolves). Three
---git calls in parallel; one that fails leaves its fields nil. With
---`opts.fetch`, those branches' remote-tracking refs are refreshed from
---origin first -- a failed fetch still counts, against the refs as they are,
---and says so in `fetch_failed`.
---@param opts { repo: string|nil, source: string, target: string, fetch: string[]|nil }
---@param cb fun(stats: ReviewDivergence)
function M.count(opts, cb)
  local cwd = opts.repo
  local s_ref, t_ref = opts.source, opts.target
  local stats, pending = {}, 3
  local function done()
    pending = pending - 1
    if pending == 0 then cb(stats) end
  end

  local function count()
    git._run({ "git", "rev-list", "--left-right", "--count", t_ref .. "..." .. s_ref },
      cwd, nil, function(res)
      local behind, ahead = (res.stdout or ""):match("^%s*(%d+)%s+(%d+)")
      if res.ok and behind then stats.behind, stats.ahead = tonumber(behind), tonumber(ahead) end
      done()
    end)
    git._run({ "git", "diff", "--shortstat", t_ref .. "..." .. s_ref }, cwd, nil, function(res)
      if res.ok then stats.files, stats.ins, stats.del = M._parse_shortstat(res.stdout) end
      done()
    end)
    -- Exit 0: merges cleanly, 1: conflicts. Anything else (git before 2.38
    -- has no --write-tree) says nothing either way.
    git._run({ "git", "merge-tree", "--write-tree", t_ref, s_ref }, cwd, nil, function(res)
      if res.code == 0 then stats.conflicts = false
      elseif res.code == 1 then stats.conflicts = true end
      done()
    end)
  end

  if not opts.fetch or #opts.fetch == 0 then return count() end
  -- Explicit refspecs: the remote-tracking refs are what gets counted, so
  -- they must move whatever the remote's fetch config says.
  local args = { "git", "fetch", "--quiet", "origin" }
  for _, b in ipairs(opts.fetch) do
    table.insert(args, "+refs/heads/" .. b .. ":refs/remotes/origin/" .. b)
  end
  git._run(args, cwd, nil, function(res)
    if not res.ok then stats.fetch_failed = true end
    count()
  end)
end

return M
