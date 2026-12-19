-- The built-in AI review provider: the Claude Code CLI, run headless.
--
--   claude -p --model <m> --safe-mode --tools "" --json-schema <schema>
--          --system-prompt <text> --output-format stream-json --verbose
--          --include-partial-messages                      (prompt on stdin)
--
-- * No API key: the CLI uses the login it already has.
-- * `--tools ""` leaves the model nothing to act with. What it reads (the MR's
--   description, the diff, other people's notes) is somebody else's text; it
--   can answer, no more.
-- * `--safe-mode` keeps the user's own Claude Code setup (CLAUDE.md, hooks,
--   plugins, MCP servers) out of the run: a hook written for interactive work
--   would otherwise speak up in the middle of a review.
-- * `--no-session-persistence`: the CLI keeps no transcript of the run, so
--   the diff and the notes do not end up in its session files.
-- * The prompt goes in on stdin: a diff does not fit a command line.
-- * The output is a stream of JSON lines. The last one (`type = "result"`)
--   carries the answer; the ones before it say what the model is doing, and
--   are passed on as progress (`request.on_progress`).
--
-- An adapter is { name, available?, estimate?, run } -- see
-- |review-ai-adapter|.

local M = {}

M.name = "claude"

-- Windows caps a command line at 32767 characters; the schema and the system
-- prompt travel on it.
local MAX_ARGV_CHARS = 30000

local ANSWER_TOOL = "StructuredOutput"

local function cfg()
  local ai = require("review.config").get().ai or {}
  return type(ai.claude) == "table" and ai.claude or {}
end

local function command()
  local cmd = cfg().cmd
  return (type(cmd) == "string" and cmd ~= "") and cmd or "claude"
end

---@return boolean ok, string|nil err
function M.available()
  local cmd = command()
  if vim.fn.executable(cmd) == 1 then return true end
  return false, string.format(
    "'%s' is not on PATH - install Claude Code and sign in (or set ai.claude.cmd)", cmd)
end

-- List prices in USD per million tokens, for the estimate before a run
-- (platform.claude.com/docs/en/about-claude/pricing, read 2026-12-19). By
-- the names `ai.models.claude` offers, each priced as the model the alias
-- stands for at that date; `ai.claude.prices` corrects or adds to them.
--   cache_write  writing the prompt to the 1-hour prompt cache
--   cache_read   reading it back from there
--   context      the model's context window, in tokens
--   over         the prices of a prompt longer than `over.tokens`
local PRICES = {
  fable = { input = 8, cache_write = 16, cache_read = 0.20, output = 40, context = 1000000 },
  opus = { input = 4, cache_write = 8, cache_read = 0.20, output = 20, context = 1000000 },
  sonnet = { input = 2, cache_write = 4, cache_read = 0.10, output = 10, context = 1000000 },
  haiku = {
    input = 0.10, cache_write = 0.20, cache_read = 0.01, output = 0.50, context = 1000000,
    over = { tokens = 100000, input = 0.50, cache_write = 1, cache_read = 0.05, output = 2.50 },
  },
}

-- The CLI asks in two requests (the answer, then the turn that closes the
-- run): the prompt is written to the prompt cache by the first and read
-- from it by the second.
local REQUESTS = 2

---The prices of `model`: the entry of that name, else the longest name that
---is part of it ("opus" for "claude-opus-..."). nil when there is none --
---or no model: the CLI's own default is not known here. Exposed for tests.
---@param model string|nil
---@return table|nil
function M._price(model)
  if type(model) ~= "string" or model == "" then return nil end
  model = model:lower()
  -- An entry of the user's replaces the built-in one of its name.
  local prices = {}
  for name, price in pairs(PRICES) do prices[name] = price end
  for name, price in pairs(type(cfg().prices) == "table" and cfg().prices or {}) do
    if type(name) == "string" and name ~= "" then prices[name:lower()] = price end
  end
  local best, best_len = nil, 0
  for name, price in pairs(prices) do
    if type(price) == "table" and #name > best_len and model:find(name, 1, true) then
      best, best_len = price, #name
    end
  end
  return best
end

---What a run would take, before it is run (|review-ai-adapter|): the prompt
---is paid as a write to the prompt cache and a read back from it, the
---answer and the thinking as `ai.claude.estimate_output_tokens` of output.
---At list prices -- on a subscription login nothing is billed per run.
---@param info { model: string|nil, tokens: integer, bytes: integer }
---@return { tokens: integer, output_tokens: integer|nil, cost_usd: number|nil, context_tokens: integer|nil }
function M.estimate(info)
  local tokens = tonumber(info.tokens) or 0
  local price = M._price(info.model)
  if not price then return { tokens = tokens } end
  local over = type(price.over) == "table" and tonumber(price.over.tokens)
      and tokens > tonumber(price.over.tokens) and price.over or {}
  local function usd(key) return tonumber(over[key]) or tonumber(price[key]) end
  local input, output = usd("input"), usd("output")
  local out = { tokens = tokens, context_tokens = tonumber(price.context) }
  if not input or not output then return out end
  local write = usd("cache_write") or input * 2
  local read = usd("cache_read") or input * 0.1
  local written = math.max(0, tonumber(cfg().estimate_output_tokens) or 30000)
  out.output_tokens = written
  out.cost_usd = (tokens * write + tokens * read * (REQUESTS - 1) + written * output) / 1e6
  return out
end

---The command line for a request. Exposed for tests.
---@param request table
---@return string[]
function M._argv(request)
  local argv = { command(), "-p" }
  if type(request.model) == "string" and request.model ~= "" then
    vim.list_extend(argv, { "--model", request.model })
  end
  local effort = cfg().effort
  if type(effort) == "string" and effort ~= "" then
    vim.list_extend(argv, { "--effort", effort })
  end
  vim.list_extend(argv, {
    "--safe-mode",
    "--tools", "",
    "--strict-mcp-config",
    "--disable-slash-commands",
    "--no-session-persistence",
    "--output-format", "stream-json",
    "--verbose",
    "--include-partial-messages",
    "--json-schema", vim.json.encode(request.schema),
    "--system-prompt", request.system,
  })
  return argv
end

local function num(v) return type(v) == "number" and v or 0 end

---The CLI's closing `result` object (or its text), as a result or an error.
---Exposed for tests.
---@param decoded table|string|nil
---@return table|nil result, string|nil err, table|nil info
function M._parse(decoded)
  if type(decoded) == "string" then
    local ok, value = pcall(vim.json.decode, decoded)
    decoded = ok and value or nil
  end
  if type(decoded) ~= "table" then
    return nil, "unreadable answer from the claude CLI"
  end
  if decoded.is_error == true then
    local why = type(decoded.result) == "string" and decoded.result ~= "" and decoded.result
        or tostring(decoded.subtype or "error")
    return nil, why
  end
  local result = decoded.structured_output
  if type(result) ~= "table" and type(decoded.result) == "string" then
    local rok, parsed = pcall(vim.json.decode, decoded.result)
    if rok and type(parsed) == "table" then result = parsed end
  end
  if type(result) ~= "table" then
    return nil, "the claude CLI returned no structured answer"
  end
  -- The model that actually answered (an alias such as "opus" resolves to one).
  local model
  if type(decoded.modelUsage) == "table" then
    -- The CLI may list a helper model next to the one that answered: the
    -- answer is the bulk of the output.
    local most = -1
    for name, usage in pairs(decoded.modelUsage) do
      local out = type(usage) == "table" and tonumber(usage.outputTokens) or 0
      if out > most then model, most = name, out end
    end
  end
  local info = { model = model, duration_ms = tonumber(decoded.duration_ms) }
  local usage = decoded.usage
  if type(usage) == "table" then
    info.tokens = {
      input = num(usage.input_tokens) + num(usage.cache_creation_input_tokens) + num(usage.cache_read_input_tokens),
      output = num(usage.output_tokens),
      -- Part of `input`: read again from the prompt cache (the CLI asks in
      -- more than one turn), at a fraction of the price.
      cached = num(usage.cache_read_input_tokens),
    }
  end
  -- What the run costs at list prices, as the CLI works it out. On a
  -- subscription login nothing is billed per run: it counts against the
  -- plan's usage instead.
  local cost = tonumber(decoded.total_cost_usd)
  if cost and cost > 0 then info.cost_usd = cost end
  return result, nil, info
end

---Turns chunks of the CLI's output into its JSON lines. Exposed for tests.
---@param on_event fun(event: table)
---@return fun(data: string|nil) feed
function M._reader(on_event)
  local pending = ""
  return function(data)
    if type(data) ~= "string" or data == "" then return end
    pending = pending .. data
    while true do
      local nl = pending:find("\n", 1, true)
      if not nl then break end
      local line = pending:sub(1, nl - 1):gsub("\r$", "")
      pending = pending:sub(nl + 1)
      if line ~= "" then
        local ok, event = pcall(vim.json.decode, line)
        if ok and type(event) == "table" then on_event(event) end
      end
    end
  end
end

---What one line of the stream says about the run, as progress events (see
---|review-ai-adapter|). `state` is carried from line to line; the closing
---line ends up in `state.result`. Exposed for tests.
---@param event table
---@param state table
---@param emit fun(progress: table)
function M._interpret(event, state, emit)
  if event.type == "result" then
    state.result = event
    return
  end
  if event.type == "system" then
    if event.subtype == "status" and event.status == "requesting" then
      emit({ status = "request sent" })
    elseif event.subtype == "thinking_tokens" and type(event.estimated_tokens) == "number" then
      emit({ tokens = { thinking_estimate = event.estimated_tokens } })
    end
    return
  end
  if event.type ~= "stream_event" or type(event.event) ~= "table" then return end
  local ev = event.event

  if ev.type == "message_start" and type(ev.message) == "table" then
    local usage = ev.message.usage
    if type(usage) == "table" then
      emit({ tokens = {
        input = num(usage.input_tokens) + num(usage.cache_creation_input_tokens) + num(usage.cache_read_input_tokens),
      } })
    end
    if type(ev.message.model) == "string" and ev.message.model ~= state.model then
      state.model = ev.message.model
      emit({ status = ev.message.model .. " has the request" })
    end
  elseif ev.type == "content_block_start" and type(ev.content_block) == "table" then
    local block = ev.content_block
    if block.type == "thinking" then
      emit({ status = "thinking" })
    elseif block.type == "text" then
      emit({ status = "writing" })
    elseif block.type == "tool_use" and block.name == ANSWER_TOOL then
      -- A second one means the first did not fit the schema: start over.
      state.answer_index = ev.index
      emit({ status = "writing the answer", answer = "", reset = true })
    elseif block.type == "tool_use" or block.type == "server_tool_use" then
      state.answer_index = nil
      emit({ status = "consulting " .. tostring(block.name or "a tool") })
    end
  elseif ev.type == "content_block_delta" and type(ev.delta) == "table" then
    local delta = ev.delta
    if delta.type == "input_json_delta" and ev.index == state.answer_index
        and type(delta.partial_json) == "string" and delta.partial_json ~= "" then
      emit({ answer = delta.partial_json })
    elseif delta.type == "text_delta" and type(delta.text) == "string" and delta.text ~= "" then
      emit({ text = delta.text })
    elseif delta.type == "thinking_delta" and type(delta.thinking) == "string" and delta.thinking ~= "" then
      emit({ text = delta.thinking })
    end
  elseif ev.type == "message_delta" and type(ev.usage) == "table" then
    -- Output of the messages before this one, plus this one's so far.
    local details = ev.usage.output_tokens_details
    state.message_output = num(ev.usage.output_tokens)
    emit({ tokens = {
      output = num(state.done_output) + state.message_output,
      thinking = type(details) == "table" and tonumber(details.thinking_tokens) or nil,
    } })
  elseif ev.type == "message_stop" then
    state.done_output = num(state.done_output) + num(state.message_output)
    state.message_output = 0
  end
end

---@param request { model: string|nil, system: string, prompt: string, schema: table, on_progress: (fun(progress: table))|nil }
---@param cb fun(result: table|nil, err: string|nil, info: table|nil)
---@return fun()|nil cancel
function M.run(request, cb)
  local ok, why = M.available()
  if not ok then
    cb(nil, why)
    return nil
  end

  local argv = M._argv(request)
  local chars = 0
  for _, arg in ipairs(argv) do chars = chars + #arg + 3 end
  if chars > MAX_ARGV_CHARS then
    cb(nil, "ai.instructions is too long to pass to the claude CLI - shorten it")
    return nil
  end

  local state = {}
  local function emit(progress)
    if type(request.on_progress) == "function" then pcall(request.on_progress, progress) end
  end
  local feed = M._reader(function(event) M._interpret(event, state, emit) end)

  local timeout = tonumber(cfg().timeout_ms)
  local cancelled, finished = false, false
  local started, proc = pcall(vim.system, argv, {
    stdin = request.prompt,
    text = true,
    -- Nothing of a project for the CLI to pick up, wherever Neovim sits.
    cwd = vim.uv.os_tmpdir(),
    timeout = (timeout and timeout > 0) and timeout or nil,
    -- Scheduled, so the lines are read in the order they arrived and before
    -- the exit below is.
    stdout = function(_, data)
      if data then vim.schedule(function() feed(data) end) end
    end,
  }, function(res)
    vim.schedule(function()
      finished = true
      feed("\n")
      if cancelled then return cb(nil, "cancelled") end
      if res.code == 124 then
        return cb(nil, "the claude CLI did not answer in time (ai.claude.timeout_ms)")
      end
      local result, err, info
      if state.result then
        result, err, info = M._parse(state.result)
      else
        err = "the claude CLI ended without an answer"
      end
      if not result and res.code ~= 0 and not state.result then
        local stderr = vim.trim(res.stderr or "")
        if stderr ~= "" then err = stderr:match("[^\n]+$") or stderr end
      end
      if not result and res.code ~= 0 then
        err = string.format("%s (claude exit code %d)", err or "failed", res.code)
      end
      cb(result, err, info)
    end)
  end)
  if not started then
    cb(nil, "could not start the claude CLI: " .. tostring(proc))
    return nil
  end

  return function()
    if finished or cancelled then return end
    cancelled = true
    pcall(proc.kill, proc, "sigterm")
  end
end

return M
