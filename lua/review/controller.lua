-- Controller: orchestrates Review sessions.
--
-- review.nvim supports multiple concurrent sessions, one per diffview tab.
-- The "active" session is the one whose tab is currently focused —
-- subcommands without an argument operate on it. Sessions are independent:
-- closing one does not affect the others.
--
-- Public surface:
--   M.open(opts)               start a new session (HEAD branch / explicit
--                              branch / iid / initial_mode)
--   M.open_or_focus(opts, mode)
--                              if a session for the resolved MR already
--                              exists, focus its tab and switch its panel
--                              mode; else start a new session in `mode`.
--   M.reopen_mr_session(opts)  reopen a closed MR + start session
--   M.close(tabnr?)            tear down a session; defaults to active
--   M.reload(tabnr, cb?)       rebuild a session from a fresh fetch (after a
--                              rebase moved the MR's base/head)
--   M.has_session()            does the current tab host a session?
--   M.get_active_ctx()         { provider, remote, branch, mr, tabnr } | nil
--   M.with_target(opts, cb)    resolve action target (active session,
--                              ephemeral by iid/branch, or current-branch
--                              picker when no session exists)
--   M.refresh_mr_details() / refresh_discussions() / refresh_participants()
--                              act on the active session's MR

local M = {}

local state_mod = require("review.state")
local config_mod = require("review.config")
local providers = require("review.providers")
local git_remote = require("review.http.git_remote")
local diffview_int = require("review.diffview.integration")
local git_log = require("review.git.log")
local divergence = require("review.git.divergence")
local readonly = require("review.diffview.readonly")
local bottom_panel = require("review.ui.bottom_panel")
local highlights = require("review.ui.highlights")
local note_preview = require("review.ui.note_preview")
local buffer_keys = require("review.ui.buffer_keys")
local review_mode = require("review.review_mode")
local notify_util = require("review.util.notify")

-- Augroups are shared across sessions — callbacks branch on the active
-- tab's session at fire time. Only one set of autocmds is needed because
-- they all condition on "is the current buffer / tab in some live session".
local VISUAL_AUGROUP = "ReviewVisualKeymaps"
local LIFECYCLE_AUGROUP = "ReviewLifecycle"

---@class ReviewCtx
---@field provider table
---@field remote table
---@field branch string
---@field mr table
---@field tabnr integer  diffview tabpage handle (the session's anchor)

---@type table<integer, ReviewCtx>
local ctx_by_tab = {}

-- MRs whose session is on its way up (see start_session): key -> os.time()
-- it started. An entry older than STARTING_TIMEOUT_S counts as lost, so a
-- start that died half-way cannot lock its MR out for good.
---@type table<string, integer>
local starting = {}
local STARTING_TIMEOUT_S = 120

local function starting_key(remote, iid)
  return table.concat({ tostring(remote.host), tostring(remote.path or remote.owner_repo), tostring(iid) }, "\n")
end

-- Per-session re-entrancy guard for close().
---@type table<integer, boolean>
local closing_by_tab = {}

-- INFO-level calls here are confirmations (events) by default; use
-- notify_util.progress() directly for low-value chatter ("looking up...").
local function notify(msg, level)
  notify_util.legacy(msg, level)
end

local function current_branch()
  local out = vim.fn.systemlist({ "git", "rev-parse", "--abbrev-ref", "HEAD" })
  if vim.v.shell_error ~= 0 or not out or #out == 0 then return "" end
  return (out[1] or ""):gsub("%s+$", "")
end

---Returns the ctx for the currently-focused tab, or nil.
function M.get_active_ctx()
  local ok, tabnr = pcall(vim.api.nvim_get_current_tabpage)
  if not ok then return nil end
  return ctx_by_tab[tabnr]
end

---The ctx of a specific session, or the active one when `tabnr` is nil.
---Actions triggered from OUTSIDE a session's tab (the note-preview float in an
---editing tab) must pass the tab they resolved, since there is no active ctx
---there.
---@param tabnr integer|nil
---@return ReviewCtx|nil
function M.get_ctx(tabnr)
  if tabnr then return ctx_by_tab[tabnr] end
  return M.get_active_ctx()
end

function M.has_session()
  return M.get_active_ctx() ~= nil
end

---The ctx a command should act on when it may be run from anywhere: the given
---tab, else the current tab's session, else the session reviewing the branch
---that is checked out (a review parked in a background tab while the code is
---read locally — the same rule the gutter signs follow).
---@param tabnr integer|nil
---@return ReviewCtx|nil
function M.resolve_ctx(tabnr)
  local ctx = M.get_ctx(tabnr)
  if ctx then return ctx end
  local _, session_tab = highlights.active_session()
  return session_tab and ctx_by_tab[session_tab] or nil
end

---Redraws a session's panel, if that panel is the one on screen.
---@param tabnr integer
function M.refresh_panel(tabnr)
  if vim.api.nvim_get_current_tabpage() == tabnr then
    if bottom_panel.is_open() then bottom_panel.refresh() end
    return
  end
  -- Its tab is not the current one (an AI review takes minutes): the panel
  -- is drawn again when the tab is entered.
  local session = state_mod.get_for_tab(tabnr)
  if session and session.panel then session.panel.stale = true end
end

-- Seconds a count of the MR against its target counts as current (FocusGained).
local DIVERGENCE_FRESH = 120

---Counts how far the session's MR head is behind origin/<target> and whether
---it merges cleanly (review.git.divergence), fetching the target first so
---the answer is about the target as it is now. The head is the forge's
---head_sha, already in the session's repo (diffview fetched it), so a source
---branch living in a fork counts as well. The previous count stays on screen
---while a new one runs. Only for open MRs; nil otherwise.
---@param tabnr integer
function M.refresh_divergence(tabnr)
  local session = state_mod.get_for_tab(tabnr)
  if not session or not session.repo then return end
  local mr = session.mr
  if not mr or mr.state ~= "opened" or not mr.head_sha
      or not mr.target_branch or mr.target_branch == "" then
    session.divergence = nil
    return
  end
  local d = session.divergence or {}
  if d.counting then return end
  d.counting = true
  session.divergence = d
  local target, head = mr.target_branch, mr.head_sha
  divergence.count({
    repo = session.repo,
    source = head,
    target = "refs/remotes/origin/" .. target,
    fetch = { target },
  }, function(stats)
    if state_mod.get_for_tab(tabnr) ~= session then return end -- closed meanwhile
    session.divergence = { stats = stats, target = target, head = head,
      at = os.time(), counting = false }
    local now = session.mr
    if now and (now.target_branch ~= target or now.head_sha ~= head) then
      -- Re-pointed or pushed while counting: that count is already stale.
      return M.refresh_divergence(tabnr)
    end
    if session.panel.mode == "info" then M.refresh_panel(tabnr) end
  end)
end

---Searches every live session for one whose MR matches `iid` (and host).
---@param remote_host string
---@param project_path string
---@param iid integer|string
---@return integer|nil tabnr, ReviewCtx|nil
function M.find_session_by_mr(remote_host, project_path, iid)
  for tabnr, c in pairs(ctx_by_tab) do
    if c.remote and c.remote.host == remote_host
        and (c.remote.path == project_path or c.remote.owner_repo == project_path)
        and c.mr and tostring(c.mr.iid) == tostring(iid) then
      return tabnr, c
    end
  end
  return nil, nil
end

local function setup_visual_keymaps()
  -- Idempotent — runs once per Neovim session, not per Review session.
  if vim.fn.exists("#" .. VISUAL_AUGROUP) == 1 then return end

  local actions_add_comment = function()
    local ok, err = pcall(function() require("review.actions.add_comment").run() end)
    if not ok then notify_util.err("review: " .. tostring(err)) end
  end
  local actions_add_suggestion = function()
    local ok, err = pcall(function() require("review.actions.add_suggestion").run() end)
    if not ok then notify_util.err("review: " .. tostring(err)) end
  end

  local group = vim.api.nvim_create_augroup(VISUAL_AUGROUP, { clear = true })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    callback = function(args)
      if not diffview_int.is_diffview_buf(args.buf) then return end
      local opts = { buffer = args.buf, silent = true, noremap = true }
      vim.keymap.set("x", "c", actions_add_comment, opts)
      vim.keymap.set("x", "s", actions_add_suggestion, opts)
    end,
  })

  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if diffview_int.is_diffview_buf(b) then
      local opts = { buffer = b, silent = true, noremap = true }
      vim.keymap.set("x", "c", actions_add_comment, opts)
      vim.keymap.set("x", "s", actions_add_suggestion, opts)
    end
  end
end

local function setup_lifecycle_autocmds()
  if vim.fn.exists("#" .. LIFECYCLE_AUGROUP) == 1 then return end

  local group = vim.api.nvim_create_augroup(LIFECYCLE_AUGROUP, { clear = true })

  -- Auto-close any session whose diffview tab handle is no longer valid
  -- (user did :tabclose, :DiffviewClose, etc). Iterates all sessions
  -- because the tabnr from <amatch> is a position, not a handle.
  vim.api.nvim_create_autocmd("TabClosed", {
    group = group,
    callback = function()
      for tabnr, _ in pairs(ctx_by_tab) do
        if not vim.api.nvim_tabpage_is_valid(tabnr) then
          M.close(tabnr)
        end
      end
    end,
  })

  -- Cursor-driven Notes panel sync. Operates on the ACTIVE session only —
  -- when user moves around in the diffview tab, the notes panel for THAT
  -- session expands EXCLUSIVELY the thread anchored to the cursor's line.
  -- Without a match, all folds collapse — keeping the panel as a passive
  -- "what's commented at my cursor" indicator.
  --
  -- The lookup is highlights.discussions_at, the same index that places the
  -- gutter icons and drives |review-note-preview| — so panel, gutter and float
  -- can never disagree about whether a line carries a note. Its `has_target`
  -- return replaces the old is_diffview_buf gate: it excludes the panel and
  -- diffview's own file panel (where collapsing would fight the user's manual
  -- zo/zR) while ADMITTING plain working-tree files of the session, which the
  -- old gate rejected.
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = group,
    callback = function(args)
      if not M.get_active_ctx() then return end
      local session = state_mod.get_active()
      if not session or session.panel.mode ~= "notes" then return end
      local line = vim.api.nvim_win_get_cursor(0)[1]
      local hits, has_target = highlights.discussions_at(args.buf, line)
      if not has_target then return end
      if #hits > 0 then
        bottom_panel.scroll_to_discussion(hits[1].discussion.id)
      else
        bottom_panel.collapse_all()
      end
    end,
  })

  -- The target moves on while you review: coming back to Neovim with the
  -- Info panel up counts again what the MR lags behind, once it is stale.
  vim.api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = function()
      local ctx = M.get_active_ctx()
      local session = ctx and state_mod.get_for_tab(ctx.tabnr)
      if not session or session.panel.mode ~= "info" or not bottom_panel.is_open() then return end
      local d = session.divergence
      if d and (d.at or 0) + DIVERGENCE_FRESH >= os.time() then return end
      M.refresh_divergence(ctx.tabnr)
    end,
  })
end

local function clear_visual_keymaps_if_empty()
  if next(ctx_by_tab) == nil then
    pcall(vim.api.nvim_del_augroup_by_name, VISUAL_AUGROUP)
  end
end

local function clear_lifecycle_autocmds_if_empty()
  if next(ctx_by_tab) == nil then
    pcall(vim.api.nvim_del_augroup_by_name, LIFECYCLE_AUGROUP)
  end
end

---Re-fetch discussions for a session and refresh its panel + signs. Defaults to
---the active session; pass `tabnr` when triggering this from another tab (see
---M.get_ctx).
---@param tabnr integer|nil
---@param on_done (fun(discussions: table[]))|nil  runs once the session holds
---  the fresh list (not when the fetch fails)
function M.refresh_discussions(tabnr, on_done)
  local ctx = M.get_ctx(tabnr)
  if not ctx then return end
  local session = state_mod.get_for_tab(ctx.tabnr)
  ctx.provider.fetch_mr_discussions(ctx.remote, ctx.mr.iid, function(discussions, err, review)
    if not discussions then
      notify((err or "failed to refresh discussions"), vim.log.levels.WARN)
      if on_done then on_done(nil, err) end
      return
    end
    if session then
      session.discussions = discussions
      -- Pending notes arrive woven into `discussions`; `review` describes the
      -- pending review itself and may switch review mode ON (never off).
      review_mode.apply(session, review)
    end
    -- bottom_panel reads the ACTIVE session's panel state, so touching it from
    -- another tab would either act on the wrong panel or index a nil session.
    if vim.api.nvim_get_current_tabpage() ~= ctx.tabnr then
      if session and session.panel then session.panel.stale = true end
    elseif bottom_panel.is_open() then
      bottom_panel.refresh()
    end
    -- Anchors FIRST: the float re-reads its threads through them, so
    -- re-rendering before this would just redraw the stale snapshot.
    highlights.refresh(discussions, ctx.tabnr)
    -- The float holds a snapshot of a thread; re-render it against the new
    -- discussions so a resolve toggle done from inside it is visible right
    -- away (and it closes if its thread is gone).
    pcall(note_preview.refresh)
    if on_done then on_done(discussions) end
  end)
end

function M.refresh_mr_details()
  local ctx = M.get_active_ctx()
  if not ctx then return end
  local session = state_mod.get_for_tab(ctx.tabnr)
  ctx.provider.fetch_mr_details(ctx.remote, ctx.mr.iid, function(mr, err)
    if not mr then
      notify((err or "failed to refresh MR"), vim.log.levels.WARN)
      return
    end
    ctx.mr = mr
    if session then session.mr = mr end
    -- A push moves the head, and with it the pipeline to show -- and what
    -- the MR lags behind its (perhaps re-pointed) target.
    require("review.ci").fetch(ctx.tabnr)
    M.refresh_divergence(ctx.tabnr)
    if type(ctx.provider.fetch_approvals) == "function" then
      ctx.provider.fetch_approvals(ctx.remote, mr.iid, function(approval)
        if approval then
          mr.approval = approval
          if session then session.mr = mr end
        end
        if bottom_panel.is_open() then bottom_panel.refresh() end
      end)
    else
      if bottom_panel.is_open() then bottom_panel.refresh() end
    end
  end)
end

function M.refresh_participants()
  local ctx = M.get_active_ctx()
  if not ctx then return end
  local session = state_mod.get_for_tab(ctx.tabnr)
  ctx.provider.fetch_participants(ctx.remote, ctx.mr.iid, function(list)
    if session then session.participants = list or {} end
    if bottom_panel.is_open() then bottom_panel.refresh() end
  end)
end

---Lazy fetcher for picker option lists. Caches per session.
---@param kind "members"|"labels"|"milestones"|"branches"
---@param cb fun(list: table[]|nil, err: string|nil)
function M.get_picker_options(kind, cb)
  local ctx = M.get_active_ctx()
  if not ctx then return cb(nil, "no session") end
  local session = state_mod.get_for_tab(ctx.tabnr)
  local cached = session and session.pickers[kind]
  if cached then return cb(cached) end
  local fn = ({
    members = ctx.provider.fetch_members,
    labels = ctx.provider.fetch_labels,
    milestones = ctx.provider.fetch_milestones,
    branches = ctx.provider.fetch_branches,
  })[kind]
  if not fn then return cb(nil, "unknown picker kind: " .. tostring(kind)) end
  fn(ctx.remote, function(list, err)
    if not list then return cb(nil, err) end
    if session then session.pickers[kind] = list end
    cb(list)
  end)
end

local function wire_panel_hooks()
  bottom_panel.hooks.on_close = function() M.close() end
  bottom_panel.hooks.on_commit_open = function(sha)
    diffview_int.open_rev(sha .. "^!")
  end
  bottom_panel.hooks.on_section_edit = function(section_id)
    require("review.actions.edit_section").run(section_id)
  end
  bottom_panel.hooks.on_comment_jump = function(target)
    require("review.actions.jump_to_comment").run(target)
  end
  bottom_panel.hooks.on_comment_delete = function(target)
    require("review.actions.delete_comment").run(target)
  end
  bottom_panel.hooks.on_comment_edit = function(target)
    require("review.actions.edit_comment").run(target)
  end
  bottom_panel.hooks.on_global_comment = function()
    require("review.actions.add_global_comment").run()
  end
  bottom_panel.hooks.on_comment_reply = function(target)
    require("review.actions.reply_comment").run(target)
  end
  bottom_panel.hooks.on_comment_resolve_toggle = function(target)
    require("review.actions.resolve_thread").run(target)
  end
  bottom_panel.hooks.on_comment_resolve_all = function()
    require("review.actions.resolve_all").run()
  end
  bottom_panel.hooks.on_review_start = function()
    require("review.actions.review_start").run()
  end
  bottom_panel.hooks.on_review_submit = function()
    require("review.actions.review_submit").run()
  end
  bottom_panel.hooks.on_review_discard = function()
    require("review.actions.review_discard").run()
  end
  -- `r`: a diff that fits the limits is reviewed at once, one that does
  -- not brings up the file picker. `R`: the picker, whatever the diff.
  bottom_panel.hooks.on_ai_run = function()
    require("review.actions.ai_review").run({ select = "over_limit" })
  end
  bottom_panel.hooks.on_ai_select = function()
    require("review.actions.ai_review").run({ select = "always" })
  end
  bottom_panel.hooks.on_ai_cancel = function()
    require("review.actions.ai_review").cancel()
  end
end

-- State tag shown in the picker. An opened-but-draft MR reads as "draft"
-- (more actionable signal than "opened"); other states pass through.
local function mr_state_tag(m)
  if m.is_draft and (m.state == "opened" or m.state == nil) then
    return "draft"
  end
  return m.state or "?"
end

local function pick_mr(mrs, cb)
  if #mrs == 0 then return cb(nil) end
  if #mrs == 1 then return cb(mrs[1]) end
  vim.ui.select(mrs, {
    prompt = "Select MR:",
    format_item = function(m)
      return string.format("!%s  [%s]  %s  (@%s)",
        tostring(m.iid), mr_state_tag(m), m.title or "", m.author_name or "?")
    end,
  }, function(choice) cb(choice) end)
end

---Builds a session table for the new diffview tab and populates it from the
---fetched payload. `initial_mode` defaults to "info".
---@param provider table
---@param remote table
---@param branch string
---@param full table
---@param initial_mode string|nil
---@param opts { quiet: boolean|nil, on_ready: fun(tabnr: integer)|nil }|nil
---  quiet: skip the "!iid opened" notification (the caller reports instead);
---  on_ready: called once the session is fully set up.
local function start_session(provider, remote, branch, full, initial_mode, opts)
  initial_mode = initial_mode or "info"
  opts = opts or {}

  -- One session per MR. The callers look for one before they load the MR,
  -- so a command run twice finds none both times and both get here. The
  -- first starts the session; the second finds it there and shows it -- or
  -- finds it still on its way up (opening the diff takes a while, and other
  -- callbacks run meanwhile) and opens nothing: no second tab for the MR.
  local existing = M.find_session_by_mr(remote.host, remote.path or remote.owner_repo, full.mr.iid)
  if existing then
    pcall(vim.api.nvim_set_current_tabpage, existing)
    if opts.on_ready then opts.on_ready(existing) end
    return
  end
  local key = starting_key(remote, full.mr.iid)
  if starting[key] and os.time() - starting[key] < STARTING_TIMEOUT_S then
    notify(string.format("!%s is already opening", tostring(full.mr.iid)))
    return
  end
  starting[key] = os.time()

  diffview_int.open(full.mr, function(ok, err, repo)
    if not ok then
      starting[key] = nil
      notify((err or "failed to open diffview"), vim.log.levels.ERROR)
      return
    end
    local tabnr = vim.api.nvim_get_current_tabpage()

    local session = state_mod.create_for_tab(tabnr)
    session.mr = full.mr
    session.commits = full.commits
    session.discussions = full.discussions
    review_mode.apply(session, full.review)
    session.participants = full.participants or {}
    session.branch = branch
    session.provider_name = provider.name
    session.repo = repo

    -- Diff stats / refs / relative dates for the Commits panel come from the
    -- local repo (the API's commit list has none). Best-effort and async:
    -- the panel renders without them and is redrawn when they arrive.
    if repo then
      git_log.load(repo, full.mr.base_sha, full.mr.head_sha, function(info)
        if state_mod.get_for_tab(tabnr) ~= session then return end  -- closed meanwhile
        session.commit_info = info
        if vim.api.nvim_get_current_tabpage() == tabnr
            and session.panel.mode == "commits"
            and bottom_panel.is_open() then
          bottom_panel.refresh()
        end
      end)
    end
    -- How far the MR is behind its target (Info, under Target branch).
    M.refresh_divergence(tabnr)

    ctx_by_tab[tabnr] = {
      provider = provider,
      remote = remote,
      branch = branch,
      mr = full.mr,
      tabnr = tabnr,
    }
    starting[key] = nil

    -- The summary an AI review left for this MR (|review-ai|), before the
    -- panel is drawn: its AI mode shows it, its Notes mode marks the notes
    -- that review wrote.
    pcall(require("review.ai").attach, tabnr)

    readonly.apply()
    setup_visual_keymaps()
    buffer_keys.attach()
    setup_lifecycle_autocmds()
    wire_panel_hooks()
    bottom_panel.open(initial_mode)
    highlights.refresh(full.discussions)
    require("review.ci").fetch(tabnr)

    if not opts.quiet then
      notify(string.format("!%s opened (%s -> %s)",
        tostring(full.mr.iid), full.mr.source_branch or "?", full.mr.target_branch or "?"))
    end
    if opts.on_ready then opts.on_ready(tabnr) end
  end)
end

---@param cb fun(provider: table|nil, remote: table|nil, err: string|nil)
local function build_provider_context(cb)
  local cfg = config_mod.get()

  local remote_info, err = git_remote.detect()
  if not remote_info then return cb(nil, nil, err or "no git remote") end

  local provider_name = providers.detect(remote_info.host, cfg)
  local provider = providers.get(provider_name)

  local remote, build_err = provider.build_remote(remote_info, cfg)
  if not remote then return cb(nil, nil, build_err or "failed to build remote") end

  cb(provider, remote, nil)
end

---Provider and remote for the repository of the cwd, with no MR involved —
---for actions that have none yet (:ReviewCreate).
M.provider_context = build_provider_context

local function resolve_branch(opts)
  local branch = opts.branch
  if branch and branch ~= "" then
    return (branch:gsub("^origin/", ""))
  end
  return current_branch()
end

---Fetches an MR by iid and starts a session. `initial_mode` controls which
---bottom panel mode the session opens in; `opts` is start_session's.
local function open_by_iid(provider, remote, iid, initial_mode, opts)
  notify_util.progress(string.format("loading !%s...", tostring(iid)))
  provider.fetch_mr_full(remote, iid, function(full, err)
    if not full then
      notify((err or "failed to load MR"), vim.log.levels.ERROR); return
    end
    if full.mr.state ~= "opened" then
      notify(string.format("!%s is %s - opening read-only diff",
        tostring(iid), full.mr.state), vim.log.levels.WARN)
    end
    start_session(provider, remote, full.mr.source_branch or "?", full, initial_mode, opts)
  end)
end

---Heal stale entries (tabs gone away under us via paths that didn't fire
---TabClosed cleanly).
local function reap_stale_sessions()
  for tabnr, _ in pairs(ctx_by_tab) do
    if not vim.api.nvim_tabpage_is_valid(tabnr) then
      M.close(tabnr)
    end
  end
end

---Resolves a target MR for one-shot actions. Three paths:
---  1. target_opts.iid    -> ephemeral ctx for that iid.
---  2. target_opts.branch -> ephemeral ctx via fetch_open_mrs(branch) -> picker.
---  3. empty target_opts  -> the ACTIVE session's ctx; or, if no active
---                           session, fall back to path 2 with current branch.
---is_ephemeral=false ONLY in path 3 when there IS an active session, signalling
---to the caller that destructive teardown (controller.close) is appropriate.
---@param target_opts { iid?: integer, branch?: string }|nil
---@param cb fun(target_ctx: table|nil, err: string|nil, is_ephemeral: boolean)
---@param state_filter "opened"|"all"|nil  default "opened" (action commands
---  only operate on open MRs; pass "all" for view-only flows like :ReviewWeb).
function M.with_target(target_opts, cb, state_filter)
  target_opts = target_opts or {}
  state_filter = state_filter or "opened"

  if vim.tbl_isempty(target_opts) then
    local active = M.get_active_ctx()
    if active then return cb(active, nil, false) end
  end

  build_provider_context(function(provider, remote, err)
    if not provider or not remote then return cb(nil, err or "setup failed", true) end

    local function finalize(iid)
      provider.fetch_mr_details(remote, iid, function(mr, derr)
        if not mr then return cb(nil, derr or "failed to load MR", true) end
        cb({
          provider = provider,
          remote = remote,
          branch = mr.source_branch or "?",
          mr = mr,
        }, nil, true)
      end)
    end

    if target_opts.iid then
      return finalize(target_opts.iid)
    end

    local branch = (target_opts.branch and target_opts.branch ~= "")
        and (target_opts.branch:gsub("^origin/", ""))
        or current_branch()
    if branch == "" then return cb(nil, "cannot determine branch", true) end

    local fetch = (state_filter == "all")
        and provider.fetch_all_mrs
        or provider.fetch_open_mrs
    local empty_msg = (state_filter == "all")
        and ("no MR for '" .. branch .. "'")
        or ("no open MR for '" .. branch .. "'")
    fetch(remote, branch, function(mrs, ferr)
      if not mrs then return cb(nil, ferr or "failed to list MRs", true) end
      if #mrs == 0 then return cb(nil, empty_msg, true) end
      pick_mr(mrs, function(chosen)
        if not chosen then return cb(nil, "cancelled", true) end
        finalize(chosen.iid)
      end)
    end)
  end)
end

---Either focuses an existing session whose MR matches the resolved target,
---or starts a new session. Used by :Review / :ReviewInfo / :ReviewCommits /
---:ReviewNotes when called with an argument.
---@param opts { iid?: integer, branch?: string }
---@param initial_mode string|nil  "info" | "commits" | "notes" — for new sessions
---@param extra { on_ready: fun(tabnr: integer)|nil }|nil
---  on_ready: called with the session's tab once it is the current one --
---  focused, or opened and fully set up. Not called when there is no
---  session in the end (no MR, a cancelled picker, an error).
function M.open_or_focus(opts, initial_mode, extra)
  opts = opts or {}
  extra = extra or {}
  initial_mode = initial_mode or "info"
  reap_stale_sessions()

  build_provider_context(function(provider, remote, err)
    if not provider or not remote then
      notify((err or "setup failed"), vim.log.levels.ERROR); return
    end

    local function focus_or_start(iid)
      local existing_tab = M.find_session_by_mr(remote.host,
        remote.path or remote.owner_repo, iid)
      if existing_tab then
        pcall(vim.api.nvim_set_current_tabpage, existing_tab)
        bottom_panel.set_mode(initial_mode)
        notify(string.format("focused !%s (panel: %s)",
          tostring(iid), initial_mode))
        if extra.on_ready then extra.on_ready(existing_tab) end
        return
      end
      open_by_iid(provider, remote, iid, initial_mode, { on_ready = extra.on_ready })
    end

    if opts.iid then
      return focus_or_start(opts.iid)
    end

    local branch = resolve_branch(opts)
    if branch == "" then
      notify("cannot determine branch", vim.log.levels.ERROR); return
    end

    notify_util.progress(string.format("looking up MRs for '%s'...", branch))
    -- open_or_focus serves both :Review and the UI commands. Use
    -- fetch_all_mrs so the user can browse closed / merged MRs too.
    -- Write-op commands (Approve / Merge / Rebase / ReviewClose) go through
    -- with_target() which keeps state_filter="opened" by default.
    provider.fetch_all_mrs(remote, branch, function(mrs, list_err)
      if not mrs then
        notify((list_err or "failed to list MRs"), vim.log.levels.ERROR); return
      end
      if #mrs == 0 then
        notify(string.format("no MR for '%s'", branch), vim.log.levels.WARN); return
      end
      pick_mr(mrs, function(chosen)
        if not chosen then return end
        focus_or_start(chosen.iid)
      end)
    end)
  end)
end

---Lists MRs via a provider fetcher that takes no branch (e.g. "review
---requested for me", "mine"), lets the user pick (auto-open on a single
---result), and starts a session — focusing an existing tab if one already
---hosts the chosen MR. Used by :ReviewRequest / :ReviewMine.
---@param list_fetcher fun(provider: table, remote: table, cb: fun(mrs: table[]|nil, err: string|nil))
---@param empty_msg string  shown when the fetcher returns zero MRs
function M.pick_and_open(list_fetcher, empty_msg)
  reap_stale_sessions()
  build_provider_context(function(provider, remote, err)
    if not provider or not remote then
      notify((err or "setup failed"), vim.log.levels.ERROR); return
    end
    list_fetcher(provider, remote, function(mrs, ferr)
      if not mrs then
        notify((ferr or "failed to list MRs"), vim.log.levels.ERROR); return
      end
      if #mrs == 0 then
        notify(empty_msg, vim.log.levels.WARN); return
      end
      pick_mr(mrs, function(chosen)
        if not chosen then return end
        local existing = M.find_session_by_mr(remote.host,
          remote.path or remote.owner_repo, chosen.iid)
        if existing then
          pcall(vim.api.nvim_set_current_tabpage, existing)
          return
        end
        open_by_iid(provider, remote, chosen.iid, "info")
      end)
    end)
  end)
end

---Start a fresh session. With multi-session enabled, "session already open"
---is no longer an error — multiple sessions coexist. If the picked MR
---already has a session, we focus it instead of duplicating (via
---open_or_focus).
function M.open(opts)
  M.open_or_focus(opts, "info")
end

---Helper: fetch full payload after reopen, then start the session.
local function reopen_and_start(provider, remote, iid, branch_hint)
  provider.fetch_mr_full(remote, iid, function(full, err)
    if not full then
      notify((err or "failed to load MR after reopen"), vim.log.levels.ERROR); return
    end
    start_session(provider, remote, full.mr.source_branch or branch_hint or "?", full, "info")
  end)
end

---Reopens a closed MR and starts a session for it.
function M.reopen_mr_session(opts)
  opts = opts or {}
  reap_stale_sessions()

  build_provider_context(function(provider, remote, err)
    if not provider or not remote then
      notify((err or "setup failed"), vim.log.levels.ERROR); return
    end

    if opts.iid then
      provider.fetch_mr_details(remote, opts.iid, function(mr, derr)
        if not mr then
          notify((derr or "failed to load MR"), vim.log.levels.ERROR); return
        end
        if mr.state == "merged" then
          notify(string.format("!%s is merged - cannot reopen", tostring(opts.iid)),
            vim.log.levels.WARN); return
        end
        if mr.state == "opened" then
          notify_util.progress(string.format("!%s is already open - starting session", tostring(opts.iid)))
          return reopen_and_start(provider, remote, opts.iid, mr.source_branch)
        end
        provider.reopen_mr(remote, opts.iid, function(ok, rerr)
          if not ok then
            notify((rerr or "failed to reopen"), vim.log.levels.ERROR); return
          end
          notify(string.format("!%s reopened", tostring(opts.iid)))
          reopen_and_start(provider, remote, opts.iid, mr.source_branch)
        end)
      end)
      return
    end

    local branch = resolve_branch(opts)
    if branch == "" then
      notify("cannot determine branch", vim.log.levels.ERROR); return
    end

    notify_util.progress(string.format("looking up closed MRs for '%s'...", branch))
    provider.fetch_closed_mrs(remote, branch, function(mrs, list_err)
      if not mrs then
        notify((list_err or "failed to list MRs"), vim.log.levels.ERROR); return
      end
      if #mrs == 0 then
        notify(string.format("no closed MR for '%s'", branch), vim.log.levels.WARN); return
      end
      pick_mr(mrs, function(chosen)
        if not chosen then return end
        provider.reopen_mr(remote, chosen.iid, function(ok, reopen_err)
          if not ok then
            notify((reopen_err or "failed to reopen"), vim.log.levels.ERROR); return
          end
          notify(string.format("!%s reopened", tostring(chosen.iid)))
          reopen_and_start(provider, remote, chosen.iid, branch)
        end)
      end)
    end)
  end)
end

---Rebuilds a session from a fresh fetch — what closing and reopening the review
---does by hand. For changes an in-place refresh can't follow: a rebase moves
---the MR's base and head, and with them the diff range the session's diffview
---was opened on, the commits, and the positions new comments are anchored to.
---
---The old session is torn down only once the new payload has arrived, so a
---failed fetch leaves it as it was. The panel mode carries over, and focus
---returns to the tab the user was in unless that was the session itself.
---@param tabnr integer
---@param on_done fun(ok: boolean, err: string|nil)|nil
function M.reload(tabnr, on_done)
  on_done = on_done or function() end
  local ctx = ctx_by_tab[tabnr]
  if not ctx then return on_done(false, "no session in that tab") end
  local session = state_mod.get_for_tab(tabnr)
  local mode = session and session.panel.mode or "info"
  local provider, remote, iid = ctx.provider, ctx.remote, ctx.mr.iid

  provider.fetch_mr_full(remote, iid, function(full, err)
    if not full then return on_done(false, err or "failed to load MR") end
    -- The session may have been closed while the fetch was in flight.
    if ctx_by_tab[tabnr] ~= ctx then return on_done(false, "session closed") end

    local prev_tab = vim.api.nvim_get_current_tabpage()
    M.close(tabnr, { quiet = true })
    start_session(provider, remote, full.mr.source_branch or ctx.branch, full, mode, {
      quiet = true,
      on_ready = function()
        if prev_tab ~= tabnr and vim.api.nvim_tabpage_is_valid(prev_tab) then
          pcall(vim.api.nvim_set_current_tabpage, prev_tab)
        end
        on_done(true)
      end,
    })
  end)
end

---Tear down a session. `tabnr` defaults to the active session's tab.
---@param tabnr integer|nil
---@param opts { quiet: boolean|nil }|nil  quiet: no "session closed" notification
function M.close(tabnr, opts)
  tabnr = tabnr or (M.get_active_ctx() and M.get_active_ctx().tabnr)
  if not tabnr then return end
  local ctx = ctx_by_tab[tabnr]
  if not ctx or closing_by_tab[tabnr] then return end
  closing_by_tab[tabnr] = true

  -- Switch to the session's tab so panel/highlight cleanups affect the
  -- right windows. Best effort — the tab may already be gone.
  if vim.api.nvim_tabpage_is_valid(tabnr) then
    pcall(vim.api.nvim_set_current_tabpage, tabnr)
  end

  -- Capture the iid before teardown wipes the ctx — we need it for the
  -- notification later.
  local closed_iid = ctx.mr and ctx.mr.iid or "?"

  -- Close the preview FIRST: it is a float in this tab, and both the panel
  -- teardown and :DiffviewClose below rearrange the tab's windows.
  pcall(note_preview.close)
  pcall(require("review.ui.commit_preview").close)
  pcall(bottom_panel.close)
  pcall(highlights.clear)
  pcall(diffview_int.close)
  pcall(require("review.ci").stop, tabnr)
  -- An AI review still reading this MR has no session to report to.
  pcall(require("review.ai").stop, tabnr)
  state_mod.delete_for_tab(tabnr)

  ctx_by_tab[tabnr] = nil
  closing_by_tab[tabnr] = nil

  -- Tear down shared autocmds + readonly only when no sessions remain.
  if next(ctx_by_tab) == nil then
    pcall(readonly.clear)
    pcall(buffer_keys.detach)
    clear_visual_keymaps_if_empty()
    clear_lifecycle_autocmds_if_empty()
  end

  -- Defer the notify so it doesn't get coalesced/suppressed by upstream
  -- notify plugins (noice, snacks) when emitted alongside a tab switch.
  -- Caller-emitted notifications (e.g. "!iid merged") render first; this
  -- one lands cleanly on the next event-loop tick.
  if opts and opts.quiet then return end
  vim.schedule(function()
    notify_util.event("session closed (!" .. tostring(closed_iid) .. ")")
  end)
end

-- Summaries of AI reviews are kept on disk until their MR is merged or
-- closed. Whoever loads the plugin triggers the look, at most once a day, at
-- which of them have outlived theirs -- an MR merged by someone else is
-- noticed without being opened here again. Nothing happens (no request
-- either) when there are no summaries. See review.ai.store.
vim.schedule(function()
  pcall(function() require("review.ai.store").sweep() end)
end)

return M
