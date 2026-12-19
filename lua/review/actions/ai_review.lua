-- Runs an AI review of the session's MR/PR (|review-ai|): settles who
-- reviews -- provider and model -- and which files are read, and hands over
-- to review.ai, which does the rest in the background.
--
-- Which files: the file picker (review.ui.file_select, |review-ai-select|)
-- shows the changed files with the size, the estimated tokens and the
-- estimated cost of what is ticked. `select` says when it comes up:
--
--   "always"      every time (:ReviewGlados by default -- `ai.select` --
--                 and `R` in the AI panel)
--   "over_limit"  only when the diff does not fit `ai.max_diff_bytes` and
--                 `ai.max_cost_usd`; one that fits starts at once (`r` in
--                 the AI panel)
--   "never"       not at all: files beyond the size limit are left out, a
--                 run over the cost limit refuses
--
-- Nothing is sent to the LLM before the picker is confirmed: what happens
-- before that -- the checks, `git diff`, the estimate -- is local.
--
-- Who reviews: the picker's Model row shows it and changes it, so with the
-- picker on its way nothing else asks. Otherwise:
--
--   provider and model both known (config, or passed in)  -> no question
--   one of them missing                                    -> asks for it
--   `ai.ask = true`                                        -> asks for both,
--                                                             starting on the
--                                                             configured values
--
-- A provider is only asked for when there is more than one to choose from.
--
-- `target` names another MR than the session at hand (`{ iid = N }` or
-- `{ branch = "..." }`): its session is brought up -- or opened -- first,
-- since a review needs one (the repository to read the diff from, the
-- pending notes, the AI panel). Without a target and without a session the
-- MR of the checked-out branch is opened, as :Review does.

local M = {}

local controller = require("review.controller")
local ai = require("review.ai")
local multi_select = require("review.ui.multi_select")
local notify_util = require("review.util.notify")

local MODES = { always = true, over_limit = true, never = true }

---One-of-many picker. `preferred` starts ticked (the first item when it is
---not on the list), so <CR> alone takes it.
---@param title string
---@param names string[]
---@param preferred string|nil
---@param cb fun(name: string)
---@param nothing string|nil  said when nothing was ticked
local function pick(title, names, preferred, cb, nothing)
  local items, known = {}, false
  for _, name in ipairs(names) do
    items[#items + 1] = { id = name, label = name }
    if name == preferred then known = true end
  end
  multi_select.open({
    title = title,
    items = items,
    single = true,
    selected_ids = { [known and preferred or names[1]] = true },
    on_submit = function(selected)
      local name = next(selected)
      if not name then
        return notify_util.warn(nothing or "nothing selected - AI review not started")
      end
      -- The picker's float is still closing: let it, before the next one.
      vim.schedule(function() cb(name) end)
    end,
  })
end

local function given(v) return type(v) == "string" and v ~= "" and v or nil end

---"claude · opus" for the picker's Model row.
local function who(choice)
  return tostring(choice.provider) .. " · " .. (choice.model or "the provider's default model")
end

---The session's MR is settled: who reviews, which files, go.
---@param ctx table  ReviewCtx of a session
---@param opts table  M.run's
local function run_in(ctx, opts)
  local st = ai.get(ctx.tabnr)
  if st and st.running then
    return notify_util.warn("an AI review of !" .. tostring(ctx.mr.iid) .. " is already running")
  end

  local cfg = ai.cfg()
  local mode = MODES[opts.select] and opts.select or (MODES[cfg.select] and cfg.select or "always")
  local ask = cfg.ask == true
  local label = "!" .. tostring(ctx.mr.iid)

  ---@param choice { provider: string, model: string|nil }
  ---@param how table|nil  review.ai.start's opts
  local function start(choice, how)
    local function go() ai.start(ctx, choice, how) end
    local doc = st and st.doc
    if cfg.threads == false and doc and doc.meta.head_sha == ctx.mr.head_sha
        and (tonumber(doc.meta.notes_created) or 0) > 0 then
      -- Without the MR's notes in front of it (`ai.threads = false`) a second
      -- run cannot know what the first one said, so it says it again.
      vim.ui.select({ "No", "Yes" }, {
        prompt = "This head already has an AI review, and with ai.threads = false another run repeats its notes. Run again?",
      }, function(answer)
        if answer == "Yes" then go() end
      end)
    else
      go()
    end
  end

  ---Reads the diff and compares it with the limits; then the picker, or --
  ---`always` being false and the diff fitting -- the review at once.
  ---@param choice { provider: string, model: string|nil }
  ---@param always boolean
  local function gate(choice, always)
    local why, warning = ai.refusal(ctx, choice)
    if why then
      if warning then return notify_util.warn(why) end
      return notify_util.err(why)
    end
    local state_mod = require("review.state")
    local diff = require("review.ai.diff")
    local estimate = require("review.ai.estimate")
    local session = state_mod.get_for_tab(ctx.tabnr)
    local mr = ctx.mr

    diff.entries(session.repo, mr.base_sha, mr.head_sha, { exclude = cfg.exclude }, function(entries, err)
      if not entries then return notify_util.err("AI review: " .. tostring(err)) end
      if state_mod.get_for_tab(ctx.tabnr) ~= session then return end -- closed meanwhile

      -- What a run sends next to the diff, with the limits on and lifted.
      local fixed = {}
      local function assess(selected, ignore)
        if fixed[ignore] == nil then fixed[ignore] = estimate.fixed(ctx, ignore) end
        return estimate.verdict(choice, (diff.size(entries, selected)), fixed[ignore], ignore)
      end

      local default = diff.default_selection(entries)
      if not always and assess(default, false).fits then
        return start(choice, { checked = true })
      end

      local any = false
      for _, entry in ipairs(entries) do
        if diff.selectable(entry) then any = true; break end
      end
      if not any then
        return notify_util.warn(string.format("nothing to review in %s: no changed file has text to send", label))
      end

      -- The files ticked the last time, while the MR is where it was then.
      local remembered = st and st.selection
      local selected = default
      if remembered and remembered.head_sha == mr.head_sha then
        selected = {}
        for _, entry in ipairs(entries) do
          if diff.selectable(entry) and remembered.selected[entry.path] then selected[entry.path] = true end
        end
      end

      local function change_model(done)
        local function with_provider(provider)
          if provider ~= choice.provider then
            local refused = ai.refusal(ctx, { provider = provider })
            if refused then return notify_util.err(refused) end
          end
          local models = type(cfg.models) == "table" and cfg.models[provider] or nil
          if type(models) ~= "table" or #models == 0 then
            if provider == choice.provider then
              return notify_util.warn(string.format(
                "no model to choose from: ai.models.%s lists none, the provider's default is used", provider))
            end
            choice.provider, choice.model = provider, nil
            return done()
          end
          pick("AI review: model (" .. provider .. ")", models, choice.model, function(model)
            choice.provider, choice.model = provider, model
            done()
          end, "nothing selected - the model stays as it was")
        end
        local providers = ai.providers()
        if #providers < 2 then return with_provider(choice.provider) end
        pick("AI review: provider", providers, choice.provider, with_provider,
          "nothing selected - the provider stays as it was")
      end

      require("review.ui.file_select").open({
        title = "AI review of " .. label .. ": files",
        entries = entries,
        selected = selected,
        who = function() return who(choice) end,
        on_model = change_model,
        assess = assess,
        on_submit = function(picked, ignore)
          if st then st.selection = { head_sha = mr.head_sha, selected = vim.deepcopy(picked) } end
          -- The picker's float is still closing.
          vim.schedule(function()
            start(choice, { selected = picked, ignore_limits = ignore, checked = true })
          end)
        end,
      })
    end)
  end

  local providers = ai.providers()

  -- The picker comes up whatever the diff: its Model row is where provider
  -- and model are shown and changed, so it starts on the configured ones.
  if mode == "always" then
    return gate({
      provider = given(opts.provider) or given(cfg.provider) or providers[1],
      model = given(opts.model) or given(cfg.model),
    }, true)
  end

  local function settled(provider, model)
    local choice = { provider = provider, model = model }
    if mode == "never" then return start(choice, nil) end
    gate(choice, false)
  end

  local function with_model(provider)
    local fixed = given(opts.model) or (not ask and given(cfg.model))
    if fixed then return settled(provider, fixed) end
    local models = type(cfg.models) == "table" and cfg.models[provider] or nil
    if type(models) ~= "table" or #models == 0 then
      -- Nothing to choose from: the provider's own default model.
      return settled(provider, given(cfg.model))
    end
    pick("AI review: model (" .. provider .. ")", models, given(cfg.model), function(model)
      settled(provider, model)
    end)
  end

  local fixed = given(opts.provider) or (not ask and given(cfg.provider))
  if fixed then return with_model(fixed) end
  if #providers == 1 then return with_model(providers[1]) end
  pick("AI review: provider", providers, given(cfg.provider), with_model)
end

---@param opts { provider: string|nil, model: string|nil, tabnr: integer|nil, select: string|nil, target: { iid: integer|nil, branch: string|nil }|nil }|nil
---  provider / model: skip the config and the question for that one
---  select: "always" | "over_limit" | "never" -- when the file picker comes
---          up (default: `ai.select`)
---  target: the MR to review, when it is not the session at hand
function M.run(opts)
  opts = opts or {}
  if not ai.enabled() then
    return notify_util.warn("AI review is switched off (ai.enabled = false, see :h review-ai)")
  end
  local target = type(opts.target) == "table" and opts.target or {}
  if vim.tbl_isempty(target) then
    local ctx = controller.resolve_ctx(opts.tabnr)
    if ctx then return run_in(ctx, opts) end
    if opts.tabnr then return notify_util.warn("no review session") end
  end
  -- No session for it yet (or another MR was named): bring one up, in the
  -- AI mode, and go on from there.
  controller.open_or_focus(target, "ai", {
    on_ready = function(tabnr)
      vim.schedule(function()
        local ctx = controller.get_ctx(tabnr)
        if ctx then run_in(ctx, opts) end
      end)
    end,
  })
end

---Cancels the AI review running in the session.
---@param tabnr integer|nil
function M.cancel(tabnr)
  local ctx = controller.resolve_ctx(tabnr)
  if not ctx then return notify_util.warn("no review session") end
  ai.cancel(ctx.tabnr)
end

return M
