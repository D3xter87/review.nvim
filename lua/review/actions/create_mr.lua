-- :ReviewCreate [target]
--
-- Opens an MR/PR from the checked-out branch. The branch must already be on
-- origin with nothing left to push -- the plugin never pushes; it says what
-- to run instead.
--
-- The target defaults to the branch the current one came from (see
-- review.git.base); an argument names it explicitly. A dialog then shows
-- what the MR would bring (commits, diffstat, how far behind the target it
-- is, conflicts -- recounted for every target picked), then target, title,
-- description, milestone, assignees (you, to start with), reviewers,
-- labels and the options the forge takes on creation
-- (provider.create_fields). <CR> on Target opens a picker of the remote
-- branches; the milestone / people / label lists load on the first <CR> on
-- their field. On success: a notification with the link, and the link in
-- the unnamed and `+` registers; "Open review" starts a session on it.

local M = {}

local controller = require("review.controller")
local git = require("review.git.rebase")
local base = require("review.git.base")
local form_dialog = require("review.ui.form_dialog")
local multi_select = require("review.ui.multi_select")
local notify_util = require("review.util.notify")
local config = require("review.config")

local function push_hint(source)
  return ("'%s' is not on origin - push it first: git push -u origin %s"):format(source, source)
end

---"feature/add-foo_bar" -> "Add foo bar", the way the forges title an MR of
---several commits.
---@param branch string
---@return string
function M._title_from_branch(branch)
  local last = branch:match("([^/]+)$") or branch
  local words = vim.trim((last:gsub("[-_]+", " ")))
  return (words:gsub("^%l", string.upper))
end

---Title and description from the commits the MR would bring: one commit
---gives its subject and body, more give the branch name. Exposed for tests.
---@param stdout string  `git log --format=%s%x1f%b%x1e` output
---@param source string
---@return string title, string description, { subject: string, body: string }[] commits
function M._prefill(stdout, source)
  local commits = {}
  for record in (stdout or ""):gmatch("[^\30]+") do
    local subject, body = record:match("^%s*(.-)\31(.*)$")
    if subject and subject ~= "" then
      table.insert(commits, { subject = subject, body = vim.trim(body or "") })
    end
  end
  if #commits == 1 then return commits[1].subject, commits[1].body, commits end
  return M._title_from_branch(source), "", commits
end

---What the `create.title` hook makes of the prefilled title: a non-blank
---string replaces it; nil or anything else keeps the built-in one, and so
---does an error (with a warning). Exposed for tests.
---@param hook function|nil
---@param info table  { branch, target, commits, title, provider }
---@return string
function M._hook_title(hook, info)
  if type(hook) ~= "function" then return info.title end
  local ok, res = pcall(hook, info)
  if not ok then
    notify_util.warn("create.title failed, using the default title: " .. tostring(res))
    return info.title
  end
  if type(res) == "string" and vim.trim(res) ~= "" then return res end
  return info.title
end

---@param value string
local function copy_url(value)
  vim.fn.setreg('"', value)
  if vim.fn.has("clipboard") == 1 then pcall(vim.fn.setreg, "+", value) end
end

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

local function plural(n, word)
  return ("%d %s%s"):format(n, word, n == 1 and "" or "s")
end

---Header lines on what the MR would bring into `target`. `stats` nil: still
---counting. A count git could not give (nil) leaves its line out. Exposed
---for tests.
---@param stats { ahead: integer|nil, behind: integer|nil, files: integer|nil,
---  ins: integer|nil, del: integer|nil, conflicts: boolean|nil }|nil
---@param target string
---@return string[]
function M._stats_lines(stats, target)
  if not stats then return { ("counting changes against %s..."):format(target) } end
  local lines = {}
  if stats.ahead == 0 then
    table.insert(lines, ("⚠ nothing to merge - no commits ahead of %s"):format(target))
  elseif stats.ahead then
    local line = plural(stats.ahead, "commit")
    if stats.files then
      line = line .. (" · %s (+%d -%d)"):format(
        plural(stats.files, "file"), stats.ins or 0, stats.del or 0)
    end
    table.insert(lines, line)
  end
  if stats.behind and stats.behind > 0 then
    table.insert(lines, ("⚠ %s behind %s"):format(plural(stats.behind, "commit"), target))
  end
  if stats.conflicts then
    table.insert(lines, ("⚠ conflicts with %s"):format(target))
  end
  return lines
end

---Counts what origin/<source> brings into origin/<target>, the way the
---forge will see it. Three git calls in parallel; one that fails leaves its
---fields nil.
local function count_stats(source, target, cb)
  local s_ref = "refs/remotes/origin/" .. source
  local t_ref = "refs/remotes/origin/" .. target
  local stats, pending = {}, 3
  local function done()
    pending = pending - 1
    if pending == 0 then cb(stats) end
  end
  git._run({ "git", "rev-list", "--left-right", "--count", t_ref .. "..." .. s_ref },
    nil, nil, function(res)
    local behind, ahead = (res.stdout or ""):match("^%s*(%d+)%s+(%d+)")
    if res.ok and behind then stats.behind, stats.ahead = tonumber(behind), tonumber(ahead) end
    done()
  end)
  git._run({ "git", "diff", "--shortstat", t_ref .. "..." .. s_ref }, nil, nil, function(res)
    if res.ok then stats.files, stats.ins, stats.del = M._parse_shortstat(res.stdout) end
    done()
  end)
  -- Exit 0: merges cleanly, 1: conflicts. Anything else (git before 2.38
  -- has no --write-tree) says nothing either way.
  git._run({ "git", "merge-tree", "--write-tree", t_ref, s_ref }, nil, nil, function(res)
    if res.code == 1 then stats.conflicts = true end
    done()
  end)
end

---@param users table[]|nil
---@return string
local function user_names(users)
  local out = {}
  for _, u in ipairs(users or {}) do table.insert(out, "@" .. (u.username or "?")) end
  return table.concat(out, ", ")
end

local function ids_of(users)
  local out = {}
  for _, u in ipairs(users or {}) do table.insert(out, u.id) end
  return out
end

---The dialog's values -> the `f` table of provider.create_mr. Exposed for
---tests.
---@param source string
---@param v table  form values: target, title, description, draft,
---  delete_source, squash, milestone (record|false), assignees / reviewers
---  (user records), labels (names); a hidden field is absent
---@return table
function M._create_fields(source, v)
  return {
    source_branch = source,
    target_branch = v.target,
    title = vim.trim(v.title),
    description = v.description,
    draft = v.draft,
    delete_source = v.delete_source,
    squash = v.squash,
    milestone_id = v.milestone and v.milestone.id or nil,
    assignee_ids = ids_of(v.assignees),
    reviewer_ids = ids_of(v.reviewers),
    labels = v.labels or {},
  }
end

---A forge list (milestones / members / labels), loaded on first use and
---kept for the rest of the dialog. `cb(nil)` after an error, reported here.
---A <CR> while the list is on its way does nothing, and so does the list
---arriving after the dialog was closed.
local function load_list(ctx, kind, cb)
  if ctx.lists[kind] then return cb(ctx.lists[kind]) end
  if ctx.loading[kind] then return end
  ctx.loading[kind] = true
  notify_util.progress(("loading %s..."):format(kind))
  ctx.provider["fetch_" .. kind](ctx.remote, function(list, err)
    vim.schedule(function()
      ctx.loading[kind] = nil
      if list then ctx.lists[kind] = list end
      if ctx.form and not ctx.form.is_open() then return end
      if not list then
        notify_util.err(("failed to load %s: %s"):format(kind, err or "?"))
        return cb(nil)
      end
      cb(list)
    end)
  end)
end

---`pick` of the Milestone field: single choice, "(none)" first.
local function pick_milestone(ctx)
  return function(current, set)
    load_list(ctx, "milestones", function(list)
      if not list then return set(nil) end
      if #list == 0 then
        notify_util.warn("no open milestones")
        return set(nil)
      end
      local items, by_id = { { id = 0, label = "(none)" } }, {}
      for _, m in ipairs(list) do
        if m.id ~= nil then
          by_id[m.id] = m
          table.insert(items, { id = m.id, label = m.title })
        end
      end
      multi_select.open({
        title = "Milestone",
        items = items,
        single = true,
        selected_ids = { [current and current.id or 0] = true },
        on_submit = function(picked)
          local m = by_id[next(picked) or 0]
          if m then return set(m, nil, m.title) end
          set(false, nil, "")
        end,
        on_cancel = function() set(nil) end,
      })
    end)
  end
end

---`pick` of Assignees / Reviewers: the project's members, you first (and
---left out when `skip_me` -- you do not review your own MR).
local function pick_users(ctx, title, skip_me)
  return function(current, set)
    load_list(ctx, "members", function(members)
      if not members then return set(nil) end
      local me = ctx.me
      local items, by_id = {}, {}
      local function add(u, label, first)
        if u.id == nil or by_id[u.id] then return end
        by_id[u.id] = u
        table.insert(items, first and 1 or #items + 1, { id = u.id, label = label })
      end
      if me and not skip_me then add(me, ("@%s  (you)"):format(me.username), true) end
      for _, u in ipairs(members) do
        if not (me and u.id == me.id) then
          add(u, ("@%s  (%s)"):format(u.username or "?", u.name or "?"))
        end
      end
      if #items == 0 then
        notify_util.warn("no project members to pick from")
        return set(nil)
      end
      local selected = {}
      for _, u in ipairs(current or {}) do selected[u.id] = true end
      multi_select.open({
        title = title,
        items = items,
        selected_ids = selected,
        on_submit = function(picked)
          local users = {}
          for _, it in ipairs(items) do
            if picked[it.id] then table.insert(users, by_id[it.id]) end
          end
          set(users, nil, user_names(users))
        end,
        on_cancel = function() set(nil) end,
      })
    end)
  end
end

---`pick` of Labels: the project's labels, any number.
local function pick_labels(ctx)
  return function(current, set)
    load_list(ctx, "labels", function(labels)
      if not labels then return set(nil) end
      if #labels == 0 then
        notify_util.warn("the project has no labels")
        return set(nil)
      end
      local items = {}
      for _, l in ipairs(labels) do table.insert(items, { id = l.name, label = l.name }) end
      local selected = {}
      for _, name in ipairs(current or {}) do selected[name] = true end
      multi_select.open({
        title = "Labels",
        items = items,
        selected_ids = selected,
        on_submit = function(picked)
          local names = {}
          for _, it in ipairs(items) do
            if picked[it.id] then table.insert(names, it.id) end
          end
          set(names, nil, table.concat(names, ", "))
        end,
        on_cancel = function() set(nil) end,
      })
    end)
  end
end

---Target, title and description chosen -- show the dialog and create.
local function open_dialog(ctx)
  local provider, source, kind = ctx.provider, ctx.source, ctx.kind
  local fields_ok = provider.create_fields or {}

  local function hint_for(name)
    local tags = {}
    if name == ctx.detected then table.insert(tags, "base") end
    if ctx.by_name[name] and ctx.by_name[name].default then table.insert(tags, "default") end
    return #tags > 0 and ("(" .. table.concat(tags, ", ") .. ")") or nil
  end

  -- Picker order: the detected base, the default branch, then the rest.
  local ordered = {}
  for _, b in ipairs(ctx.candidates) do table.insert(ordered, b.name) end
  local function rank(name)
    if name == ctx.detected then return 0 end
    if ctx.by_name[name].default then return 1 end
    return 2
  end
  table.sort(ordered, function(a, b)
    local ra, rb = rank(a), rank(b)
    if ra ~= rb then return ra < rb end
    return a < b
  end)

  -- Counted once per target; the header shows the one of the current target.
  local form
  local function ensure_stats(target)
    if ctx.stats[target] ~= nil or ctx.counting[target] then return end
    ctx.counting[target] = true
    count_stats(source, target, function(stats)
      ctx.stats[target] = stats
      if form then form.refresh() end
    end)
  end
  ensure_stats(ctx.target)

  local me = ctx.me
  local _, _, handle = form_dialog.open({
    title = "Create " .. kind,
    header = function(v)
      local lines = { "Source: " .. source }
      vim.list_extend(lines, M._stats_lines(ctx.stats[v.target], v.target))
      return lines
    end,
    fields = {
      {
        id = "target", kind = "choice", label = "Target",
        value = ctx.target, hint = hint_for(ctx.target),
        pick = function(_, set)
          vim.ui.select(ordered, {
            prompt = "Target branch",
            format_item = function(name)
              local h = hint_for(name)
              return h and (name .. "  " .. h) or name
            end,
          }, function(name)
            if name then ensure_stats(name) end
            set(name, name and hint_for(name) or nil)
          end)
        end,
      },
      { id = "title", kind = "text", label = "Title", value = ctx.title,
        single_line = true, prompt = kind .. " title", max_lines = 2 },
      { id = "description", kind = "text", label = "Description", value = ctx.description,
        prompt = kind .. " description", max_lines = 4 },
      { id = "milestone", kind = "choice", label = "Milestone", value = false, display = "",
        pick = pick_milestone(ctx), hidden = not provider.fetch_milestones },
      { id = "assignees", kind = "choice", label = "Assignees",
        value = me and { me } or {}, display = me and user_names({ me }) or "",
        pick = pick_users(ctx, "Assignees", false), hidden = not provider.fetch_members,
        max_lines = 2 },
      { id = "reviewers", kind = "choice", label = "Reviewers", value = {}, display = "",
        pick = pick_users(ctx, "Reviewers", true), hidden = not provider.fetch_members,
        max_lines = 2 },
      { id = "labels", kind = "choice", label = "Labels", value = {}, display = "",
        pick = pick_labels(ctx), hidden = not provider.fetch_labels, max_lines = 2 },
      { id = "draft", kind = "checkbox", label = "Draft", value = false },
      { id = "delete_source", kind = "checkbox", label = "Delete source branch after merge",
        value = true, hidden = not fields_ok.delete_source },
      { id = "squash", kind = "checkbox", label = "Squash commits on merge",
        value = false, hidden = not fields_ok.squash },
      { id = "open_review", kind = "checkbox", label = "Open review after create", value = false },
    },
    actions = { { id = "create", label = "Create " .. kind } },
    -- Runs with the dialog still open, so nothing typed is lost.
    validate = function(v)
      if not v.title or vim.trim(v.title) == "" then return "the title is required" end
      for _, mr in ipairs(ctx.open_mrs) do
        if mr.target_branch == v.target then
          return ("!%s is already open for %s -> %s"):format(tostring(mr.iid), source, v.target)
        end
      end
    end,
    on_submit = function(_, v)
      notify_util.progress(("creating %s %s -> %s..."):format(kind, source, v.target))
      provider.create_mr(ctx.remote, M._create_fields(source, v), function(ok, err, mr, warning)
        vim.schedule(function()
          if not ok then
            return notify_util.err(("failed to create %s: %s"):format(kind, err or "?"))
          end
          local iid = tostring(mr and mr.iid or "?")
          local url = mr and mr.web_url or ""
          if url ~= "" then copy_url(url) end
          notify_util.event(("!%s created (%s -> %s) %s"):format(iid, source, v.target, url))
          if warning then
            notify_util.warn(("!%s created, but not all of it was set - %s"):format(iid, warning))
          end
          if v.open_review and mr and mr.iid then controller.open({ iid = mr.iid }) end
        end)
      end)
    end,
  })
  form = handle
  ctx.form = handle
end

---Forge data in hand: resolve the target, prefill from git, open the dialog.
local function with_forge(ctx, wanted)
  ctx.by_name = {}
  ctx.candidates = {}
  for _, b in ipairs(ctx.branches) do
    ctx.by_name[b.name] = b
    if b.name ~= ctx.source then table.insert(ctx.candidates, b) end
  end
  -- No "is the source on the forge" check against this list: it is capped
  -- (GitLab 500, GitHub 1000 branches), and the forge refuses an unknown
  -- source branch by itself.
  if #ctx.candidates == 0 then
    return notify_util.err("no other branch on the remote to open the " .. ctx.kind .. " against")
  end

  local function with_target(target)
    ctx.target = target
    git._run({ "git", "log", "--format=%s%x1f%b%x1e",
      "refs/remotes/origin/" .. target .. "..HEAD" }, nil, nil, function(res)
      local commits = {}
      if res.ok then
        ctx.title, ctx.description, commits = M._prefill(res.stdout, ctx.source)
      else
        ctx.title, ctx.description = M._title_from_branch(ctx.source), ""
      end
      ctx.title = M._hook_title(config.get().create.title, {
        branch = ctx.source,
        target = target,
        commits = commits,
        title = ctx.title,
        provider = ctx.provider.name,
      })
      open_dialog(ctx)
    end)
  end

  base.detect(ctx.source, ctx.branches, function(detected)
    ctx.detected = detected
    if wanted then
      local function unknown()
        notify_util.err(("no branch '%s' on the remote to target"):format(wanted))
      end
      if wanted == ctx.source then return unknown() end
      if ctx.by_name[wanted] then return with_target(wanted) end
      -- Past the list's cap: a local origin/<wanted> is good enough.
      return git._run({ "git", "rev-parse", "--verify", "--quiet", "refs/remotes/origin/" .. wanted },
        nil, nil, function(res)
        if not res.ok then return unknown() end
        ctx.by_name[wanted] = { name = wanted }
        table.insert(ctx.candidates, ctx.by_name[wanted])
        with_target(wanted)
      end)
    end
    if not detected then return notify_util.err("cannot pick a target branch") end
    with_target(detected)
  end)
end

---@param opts { target: string|nil }|nil
function M.run(opts)
  opts = opts or {}
  local wanted = opts.target
  if wanted == "" then wanted = nil end
  if wanted then wanted = wanted:gsub("^origin/", "") end

  local source = git.current_branch()
  if not source then
    return notify_util.err("detached HEAD - check out the branch to open an MR/PR for")
  end

  git._run({ "git", "rev-parse", "--verify", "--quiet", "refs/remotes/origin/" .. source },
    nil, nil, function(res)
    if not res.ok then return notify_util.err(push_hint(source)) end
    git._run({ "git", "rev-list", "--count", "refs/remotes/origin/" .. source .. "..HEAD" },
      nil, nil, function(count)
      local ahead = tonumber(vim.trim(count.stdout or "")) or 0
      if count.ok and ahead > 0 then
        return notify_util.err(("%d local commit(s) on '%s' not pushed - push first: git push")
          :format(ahead, source))
      end

      controller.provider_context(function(provider, remote, err)
        if not provider or not remote then
          return notify_util.err(err or "setup failed")
        end
        if not provider.create_mr then
          return notify_util.err(provider.name .. " provider cannot create MRs")
        end
        local ctx = {
          provider = provider,
          remote = remote,
          source = source,
          kind = provider.name == "github" and "PR" or "MR",
          lists = {},     -- milestones / members / labels, loaded on first <CR>
          loading = {},   -- kind -> true while its list is on the way
          stats = {},     -- target -> what the MR brings into it
          counting = {},  -- target -> true while its stats are on the way
        }
        notify_util.progress(("loading branches for %s..."):format(source))

        -- Branches, the branch's open MRs and you, in parallel. A failed MR
        -- list only drops the duplicate check -- the forge refuses a
        -- duplicate anyway; without you, Assignees starts empty.
        local pending = 3
        local branches_err
        local function done()
          pending = pending - 1
          if pending > 0 then return end
          vim.schedule(function()
            if not ctx.branches then
              return notify_util.err("failed to load branches: " .. (branches_err or "?"))
            end
            with_forge(ctx, wanted)
          end)
        end
        provider.fetch_branches(remote, function(list, berr)
          ctx.branches, branches_err = list, berr
          done()
        end)
        provider.fetch_open_mrs(remote, source, function(mrs)
          ctx.open_mrs = mrs or {}
          done()
        end)
        if provider.fetch_current_user then
          provider.fetch_current_user(remote, function(user)
            ctx.me = user
            done()
          end)
        else
          done()
        end
      end)
    end)
  end)
end

return M
