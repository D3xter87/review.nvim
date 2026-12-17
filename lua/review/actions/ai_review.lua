-- Runs an AI review of the session's MR/PR (|review-ai|): settles who
-- reviews -- provider and model, from the config or by asking -- and hands
-- over to review.ai, which does the rest in the background.
--
--   provider and model both known (config, or passed in)  -> starts at once
--   one of them missing                                    -> asks for it
--   `ai.ask = true`                                        -> asks for both,
--                                                             starting on the
--                                                             configured values
--
-- A provider is only asked for when there is more than one to choose from.

local M = {}

local controller = require("review.controller")
local ai = require("review.ai")
local multi_select = require("review.ui.multi_select")
local notify_util = require("review.util.notify")

---One-of-many picker. `preferred` starts ticked (the first item when it is
---not on the list), so <CR> alone takes it.
---@param title string
---@param names string[]
---@param preferred string|nil
---@param cb fun(name: string)
local function pick(title, names, preferred, cb)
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
        return notify_util.warn("nothing selected - AI review not started")
      end
      -- The picker's float is still closing: let it, before the next one.
      vim.schedule(function() cb(name) end)
    end,
  })
end

---@param opts { provider: string|nil, model: string|nil, tabnr: integer|nil }|nil
---  provider / model: skip the config and the question for that one
function M.run(opts)
  opts = opts or {}
  local ctx = controller.resolve_ctx(opts.tabnr)
  if not ctx then return notify_util.warn("no review session") end
  if not ai.enabled() then
    return notify_util.warn("AI review is switched off (ai.enabled = false, see :h review-ai)")
  end
  local st = ai.get(ctx.tabnr)
  if st and st.running then
    return notify_util.warn("an AI review of !" .. tostring(ctx.mr.iid) .. " is already running")
  end

  local cfg = ai.cfg()
  local ask = cfg.ask == true
  local function given(v) return type(v) == "string" and v ~= "" and v or nil end

  local function start(provider, model)
    local function go() ai.start(ctx, { provider = provider, model = model }) end
    local doc = st and st.doc
    if cfg.threads == false and doc and doc.meta.head_sha == ctx.mr.head_sha
        and (tonumber(doc.meta.notes_created) or 0) > 0 then
      -- Without the MR's notes in front of it (`ai.threads = false`) a second
      -- run cannot know what the first one said, so it says it again.
      vim.ui.select({ "No", "Yes" }, {
        prompt = "This head already has an AI review, and with ai.threads = false another run repeats its notes. Run again?",
      }, function(choice)
        if choice == "Yes" then go() end
      end)
    else
      go()
    end
  end

  local function with_model(provider)
    local fixed = given(opts.model) or (not ask and given(cfg.model))
    if fixed then return start(provider, fixed) end
    local models = type(cfg.models) == "table" and cfg.models[provider] or nil
    if type(models) ~= "table" or #models == 0 then
      -- Nothing to choose from: the provider's own default model.
      return start(provider, given(cfg.model))
    end
    pick("AI review: model (" .. provider .. ")", models, given(cfg.model), function(model)
      start(provider, model)
    end)
  end

  local fixed = given(opts.provider) or (not ask and given(cfg.provider))
  if fixed then return with_model(fixed) end
  local providers = ai.providers()
  if #providers == 1 then return with_model(providers[1]) end
  pick("AI review: provider", providers, given(cfg.provider), with_model)
end

---Cancels the AI review running in the session.
---@param tabnr integer|nil
function M.cancel(tabnr)
  local ctx = controller.resolve_ctx(tabnr)
  if not ctx then return notify_util.warn("no review session") end
  ai.cancel(ctx.tabnr)
end

return M
