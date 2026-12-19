-- What an AI review would send and what it would take, worked out before
-- anything is sent: for the file picker (review.ui.file_select) and for the
-- check of the limits a run has to fit.
--
--   bytes    the diff of the files chosen (review.ai.diff.size) plus
--            everything else a run sends: the instructions, the answer's
--            schema, the MR's text, its conversation, the summary of an
--            earlier run. All of it is known locally -- the conversation
--            from the session's copy, which a run fetches again, so that
--            part is close, not exact.
--   tokens   bytes / `ai.bytes_per_token`. A guess: only the provider
--            counts tokens.
--   cost     the adapter's, when it has an `estimate` (|review-ai-adapter|).
--            No price and no model name lives here: without one the
--            estimate is tokens alone, and `ai.max_cost_usd` is not checked.

local M = {}

local state_mod = require("review.state")

local function ai() return require("review.ai") end

---@param n any
---@return number|nil  nil for "no limit" (nil, 0, negative, not a number)
local function limit(n)
  n = tonumber(n)
  return (n and n > 0) and n or nil
end

---The limits a run has to fit: `ai.max_diff_bytes`, `ai.max_cost_usd`.
---None with `ignore`.
---@param ignore boolean|nil
---@return { bytes: number|nil, cost: number|nil }
function M.limits(ignore)
  if ignore then return {} end
  local cfg = ai().cfg()
  return { bytes = limit(cfg.max_diff_bytes), cost = limit(cfg.max_cost_usd) }
end

---Bytes of what a run sends next to the diff.
---@param ctx table  ReviewCtx of a session
---@param ignore boolean|nil  the limits are lifted: every thread is sent
---@return integer
function M.fixed(ctx, ignore)
  local session = ctx.tabnr and state_mod.get_for_tab(ctx.tabnr)
  if not session then return 0 end
  local cfg = ai().cfg()
  local st = session.ai or {}
  local threads
  if cfg.threads ~= false then
    local threads_mod = require("review.ai.threads")
    threads = threads_mod.build(session.discussions, {
      provider_name = ctx.provider and ctx.provider.name,
      author = ctx.mr.author_name,
      me = threads_mod.reviewer(session.discussions),
      ai_note_ids = st.note_ids,
      max_bytes = (not ignore) and cfg.max_threads_bytes or nil,
    })
  end
  -- `ai.instructions` may be a function of the user's: one that fails says
  -- so when the review runs.
  local ok, request = pcall(require("review.ai.prompt").build, ai().prompt_input(ctx, session, {
    diff = { text = "", skipped = {} },
    threads = threads,
  }))
  if not ok or type(request) ~= "table" then return 0 end
  local encoded, schema = pcall(vim.json.encode, request.schema)
  return #request.system + #request.prompt + (encoded and #schema or 0)
end

---@class ReviewAiEstimate
---@field bytes integer            the whole prompt
---@field tokens integer           input tokens, estimated
---@field output_tokens integer|nil  what the cost assumes the model writes
---@field cost_usd number|nil      nil = not known for this provider / model
---@field context_tokens integer|nil  the model's context window, when known

---@param choice { provider: string|nil, model: string|nil }
---@param bytes integer  the whole prompt
---@return ReviewAiEstimate
function M.of(choice, bytes)
  local per = tonumber(ai().cfg().bytes_per_token)
  if not per or per <= 0 then per = 3 end
  local tokens = math.ceil(bytes / per)
  local out = { bytes = bytes, tokens = tokens }
  local adapter = ai().adapter(choice.provider)
  if type(adapter) == "table" and type(adapter.estimate) == "function" then
    local ok, est = pcall(adapter.estimate, { model = choice.model, tokens = tokens, bytes = bytes })
    if ok and type(est) == "table" then
      for _, key in ipairs({ "tokens", "output_tokens", "cost_usd", "context_tokens" }) do
        local value = tonumber(est[key])
        if value and value >= 0 then out[key] = value end
      end
    end
  end
  return out
end

---@class ReviewAiVerdict : ReviewAiEstimate
---@field diff_bytes integer
---@field limit_bytes number|nil
---@field limit_cost number|nil
---@field over_bytes number|nil    by how much the diff is over its limit
---@field over_cost number|nil     by how much the cost is over its limit
---@field cost_unchecked boolean   there is a cost limit and no cost to compare
---@field ignored boolean          the limits were lifted
---@field fits boolean             within every limit that could be checked

---Does a diff of `diff_bytes` fit the limits, with this provider and model?
---@param choice { provider: string|nil, model: string|nil }
---@param diff_bytes integer   review.ai.diff.size of the files chosen
---@param fixed integer        M.fixed
---@param ignore boolean|nil   the limits are lifted for this run
---@return ReviewAiVerdict
function M.verdict(choice, diff_bytes, fixed, ignore)
  local out = M.of(choice, diff_bytes + fixed) --[[@as ReviewAiVerdict]]
  local limits = M.limits(ignore)
  out.diff_bytes = diff_bytes
  out.limit_bytes, out.limit_cost = limits.bytes, limits.cost
  out.ignored = ignore == true
  if limits.bytes and diff_bytes > limits.bytes then out.over_bytes = diff_bytes - limits.bytes end
  if limits.cost and out.cost_usd and out.cost_usd > limits.cost then
    out.over_cost = out.cost_usd - limits.cost
  end
  out.cost_unchecked = limits.cost ~= nil and out.cost_usd == nil
  out.fits = out.over_bytes == nil and out.over_cost == nil
  return out
end

return M
