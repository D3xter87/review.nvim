-- AI review of a session's MR/PR: an LLM reads the diff, and what it has to
-- say becomes
--
--   * PENDING notes -- line comments, suggestions, replies in existing
--     threads, general questions -- that the reviewer edits, deletes and
--     submits like their own (review.review_mode);
--   * a private summary that stays on this machine (review.ai.store) and is
--     shown in the panel's AI mode.
--
-- Next to the diff the model reads the MR's conversation as it is now
-- (review.ai.threads) and the summary of an earlier run, so a second review
-- continues the first: it does not repeat what was said, and it sees what
-- was answered since. While it works, what it is doing is shown in the AI
-- panel (`running.live`); the summary appears when it is done.
--
-- The LLM sits behind an adapter (config `ai.adapters`, built-in: the Claude
-- Code CLI, review.ai.claude), so the feature depends on no AI plugin.
--
-- Which files are read is the caller's to say (`M.start`'s `opts`): the
-- command asks in the file picker first (review.actions.ai_review,
-- review.ui.file_select). Left alone, a run reads what fits the limits.
--
-- What this module guarantees, whatever the model answers:
--   * Nothing is published. Notes and replies are created through
--     `create_pending` only; a forge that cannot hold notes back gets no AI
--     review at all.
--   * The summary never reaches the forge.
--   * A line the model names is checked against the diff before it is used
--     (review.ai.anchors); a remark without a valid line goes to the summary.
--   * A result is dropped when its session is gone or the MR's head moved
--     while the model was reading: its line numbers describe another diff.

local M = {}

local state_mod = require("review.state")
local config_mod = require("review.config")
local notify_util = require("review.util.notify")
local store = require("review.ai.store")

local BUILTIN = { claude = "review.ai.claude" }

-- Required lazily: the controller loads the panel, and the panel loads this.
local function controller() return require("review.controller") end

function M.cfg()
  local ai = config_mod.get().ai
  return type(ai) == "table" and ai or {}
end

function M.enabled()
  return M.cfg().enabled ~= false
end

-- ------------------------------------------------------------- adapters

---Names of the providers there are: the built-in ones and `ai.adapters`.
---@return string[]
function M.providers()
  local seen, out = {}, {}
  for name in pairs(BUILTIN) do seen[name] = true end
  for name, adapter in pairs(type(M.cfg().adapters) == "table" and M.cfg().adapters or {}) do
    if type(name) == "string" and type(adapter) == "table" then seen[name] = true end
  end
  for name in pairs(seen) do out[#out + 1] = name end
  table.sort(out)
  return out
end

---@param name string|nil
---@return table|nil adapter, string|nil err
function M.adapter(name)
  if type(name) ~= "string" or name == "" then return nil, "no AI provider chosen" end
  local configured = type(M.cfg().adapters) == "table" and M.cfg().adapters[name] or nil
  if configured ~= nil then
    if type(configured) == "table" and type(configured.run) == "function" then return configured end
    return nil, string.format("ai.adapters.%s needs a run(request, cb) function (see :h review-ai-adapter)", name)
  end
  if BUILTIN[name] then return require(BUILTIN[name]) end
  return nil, "unknown AI provider: " .. name
end

-- ---------------------------------------------------------------- state

---What a running review is doing, for the AI panel.
---@class ReviewAiLive
---@field log { at: integer, text: string }[]
---@field answer string   the answer's JSON as far as it is written
---@field text string     free text the model wrote (tail)
---@field tokens { input: integer|nil, output: integer|nil, thinking: integer|nil, thinking_estimate: integer|nil }

---@class ReviewAiState
---@field running { provider: string, model: string|nil, started: integer, phase: string, cancel: (fun())|nil, cancelled: boolean|nil, live: ReviewAiLive }|nil
---@field doc ReviewAiDoc|nil      the summary shown in the AI panel
---@field note_ids table<any, boolean>  pending notes an AI review created
---@field err string|nil           why the last run failed
---@field selection { head_sha: string, selected: table<string, boolean> }|nil  the files ticked in the picker the last time, for the head they were ticked on

---@param session table
---@return ReviewAiState
local function ai_state(session)
  session.ai = session.ai or { note_ids = {} }
  return session.ai
end

---The AI state of the session in `tabnr` (default: the current tab's).
---@param tabnr integer|nil
---@return ReviewAiState|nil
function M.get(tabnr)
  local session = tabnr and state_mod.get_for_tab(tabnr) or state_mod.get_active()
  return session and ai_state(session) or nil
end

---Was this pending note written by an AI review? Told apart locally, by what
---appeared in the pending review while one was saving its notes: the note
---itself carries no mark, since its text is what gets published.
---@param note_id any
---@param tabnr integer|nil
---@return boolean
function M.is_ai_note(note_id, tabnr)
  local st = M.get(tabnr)
  return st ~= nil and note_id ~= nil and st.note_ids[note_id] == true
end

local function ids_from(text)
  local ids = {}
  for id in tostring(text or ""):gmatch("[^,%s]+") do ids[id] = true end
  return ids
end

local function ids_to(ids)
  local list = {}
  for id in pairs(ids) do list[#list + 1] = tostring(id) end
  table.sort(list)
  return table.concat(list, ",")
end

local function mr_key(ctx)
  local remote = ctx.remote or {}
  return remote.host, remote.path or remote.owner_repo, ctx.mr and ctx.mr.iid
end

---The panel of the session in `tabnr` has something new to show. Its rows
---are drawn again when they are the AI mode's -- or when `full` says the
---other modes changed too (new notes). Otherwise only the winbar is, with
---its "AI review running" marker: a redraw of the Notes or Commits rows
---would move the reader's cursor and close the float they have open.
---@param tabnr integer
---@param full boolean|nil
local function redraw(tabnr, full)
  local c = package.loaded["review.controller"]
  if not c then return end
  local session = state_mod.get_for_tab(tabnr)
  local mode = session and session.panel and session.panel.mode
  -- A tab that is not the current one is only marked for a redraw.
  if full or mode == "ai" or vim.api.nvim_get_current_tabpage() ~= tabnr then
    pcall(c.refresh_panel, tabnr)
    return
  end
  local panel = package.loaded["review.ui.bottom_panel"]
  if panel and panel.refresh_winbar then pcall(panel.refresh_winbar) end
end

---A session has started: bring back the summary written for its MR -- or,
---for an MR that is merged or closed, delete it.
---@param tabnr integer
function M.attach(tabnr)
  local ctx = controller().get_ctx(tabnr)
  local session = state_mod.get_for_tab(tabnr)
  if not ctx or not session or not ctx.mr then return end
  local host, project, iid = mr_key(ctx)
  if ctx.mr.state == "merged" or ctx.mr.state == "closed" then
    store.forget(host, project, iid)
    return
  end
  if not M.enabled() then return end
  local doc = store.load(host, project, iid, ctx.mr.head_sha)
  if not doc then return end
  local st = ai_state(session)
  st.doc = doc
  st.note_ids = ids_from(doc.meta.note_ids)
end

---The MR of `ctx` was merged or closed: its summary has nothing left to
---prepare for.
---@param ctx table|nil  ReviewCtx (a session's or an ephemeral one)
function M.forget(ctx)
  if not ctx or not ctx.mr then return end
  local host, project, iid = mr_key(ctx)
  store.forget(host, project, iid)
end

-- ----------------------------------------------------------------- run

local function plural(n, word)
  return string.format("%d %s%s", n, word, n == 1 and "" or "s")
end

local function pending_ids(discussions)
  local ids = {}
  for _, d in ipairs(discussions or {}) do
    for _, n in ipairs(d.notes or {}) do
      if n.pending and n.id ~= nil then ids[n.id] = true end
    end
  end
  return ids
end

---The summary as it is stored and shown: the model's text, then everything
---that did not become a note, so nothing it said is lost.
local function document_body(summary, unanchored, failed, skipped, omitted_threads)
  local out = { vim.trim(summary) }
  if #unanchored > 0 then
    out[#out + 1] = ""
    out[#out + 1] = "## Remarks without a line"
    out[#out + 1] = ""
    for _, u in ipairs(unanchored) do vim.list_extend(out, u) end
  end
  if #failed > 0 then
    out[#out + 1] = ""
    out[#out + 1] = "## Notes that were not saved"
    out[#out + 1] = ""
    for _, f in ipairs(failed) do
      out[#out + 1] = string.format("- %s (%s)", f.label, f.err)
      for _, l in ipairs(vim.split(f.body, "\n", { plain = true })) do out[#out + 1] = "  " .. l end
    end
  end
  if #skipped > 0 then
    out[#out + 1] = ""
    out[#out + 1] = "## Files not reviewed"
    out[#out + 1] = ""
    for _, s in ipairs(skipped) do out[#out + 1] = string.format("- `%s`: %s", s.path, s.reason) end
  end
  if #omitted_threads > 0 then
    out[#out + 1] = ""
    out[#out + 1] = "## Threads the model did not see"
    out[#out + 1] = ""
    out[#out + 1] = "Too much text for `ai.max_threads_bytes`; a remark may repeat what these say."
    out[#out + 1] = ""
    for _, label in ipairs(omitted_threads) do out[#out + 1] = "- " .. label end
  end
  return table.concat(out, "\n")
end

---The summary of the run before this one, for the model to continue from.
---@param st ReviewAiState
---@param head string|nil  the head the next run reads
local function previous_of(st, head)
  return st.doc and {
    body = st.doc.body,
    head_sha = st.doc.meta.head_sha,
    created = st.doc.meta.created,
    same_head = st.doc.meta.head_sha == head,
  } or nil
end

---What review.ai.prompt.build is given for the session's MR. `parts.diff`
---and `parts.threads` are the caller's; `mr` and `previous` default to the
---session's (`previous = false`: there is none).
---@param ctx table  ReviewCtx of a session
---@param session table
---@param parts { diff: table, threads: table|nil, mr: table|nil, previous: table|false|nil }
---@return ReviewAiPromptInput
function M.prompt_input(ctx, session, parts)
  local cfg = M.cfg()
  local mr = parts.mr or ctx.mr
  local previous = parts.previous
  if previous == nil then previous = previous_of(ai_state(session), mr.head_sha) end
  return {
    mr = mr,
    commits = session.commits,
    diff = parts.diff,
    language = cfg.language,
    instructions = cfg.instructions,
    target = require("review.ci").target(ctx.tabnr),
    threads = parts.threads,
    previous = previous or nil,
  }
end

---Why an AI review of the session's MR cannot start, as far as that is
---known without asking anybody: nil when nothing stands in its way.
---`choice.provider` may be missing while the provider is not chosen yet.
---@param ctx table  ReviewCtx of a session
---@param choice { provider: string|nil }|nil
---@return string|nil why, boolean|nil warning  a warning, not an error
function M.refusal(ctx, choice)
  local session = ctx.tabnr and state_mod.get_for_tab(ctx.tabnr)
  if not session then return "no review session", true end
  if not M.enabled() then
    return "AI review is switched off (ai.enabled = false, see :h review-ai)", true
  end
  local mr = ctx.mr
  local label = "!" .. tostring(mr.iid)
  if mr.state ~= "opened" then
    return string.format("%s is %s: there is no review to add notes to", label, tostring(mr.state)), true
  end
  if not require("review.review_mode").is_supported(ctx) then
    return "pending reviews are not available on this server, so an AI review has nowhere to keep its notes unpublished", true
  end
  if ai_state(session).running then
    return "an AI review of " .. label .. " is already running", true
  end
  if choice and choice.provider then
    local adapter, adapter_err = M.adapter(choice.provider)
    if not adapter then return adapter_err end
    if type(adapter.available) == "function" then
      local ok, usable, why = pcall(adapter.available)
      if not ok then return "ai adapter: " .. tostring(usable) end
      if not usable then return why or (choice.provider .. " is not available") end
    end
  end
  if not session.repo then
    return "the review has no local repository to read the diff from"
  end
  return nil
end

---Starts an AI review of the session's MR with the chosen provider and
---model. Everything after this is asynchronous; the outcome is a
---notification, new pending notes and the AI panel.
---
---`opts.selected` names the files to read (paths of the diff, ticked in the
---file picker): the others are left out as "not selected". Without it the
---run reads every text file `ai.exclude` does not name, as far as they fit
---`ai.max_diff_bytes`. `opts.ignore_limits` lifts that limit,
---`ai.max_threads_bytes` and `ai.max_cost_usd` for this run.
---`opts.checked`: the caller has compared the run with the limits already
---(the picker was confirmed, or the diff was found to fit) -- otherwise a
---run whose estimated cost is over `ai.max_cost_usd` refuses.
---@param ctx table  ReviewCtx of a session
---@param choice { provider: string, model: string|nil }
---@param opts { selected: table<string, boolean>|nil, ignore_limits: boolean|nil, checked: boolean|nil }|nil
function M.start(ctx, choice, opts)
  opts = opts or {}
  local tabnr = ctx.tabnr
  local why, warning = M.refusal(ctx, { provider = choice.provider or "" })
  if why then
    if warning then return notify_util.warn(why) end
    return notify_util.err(why)
  end
  local session = state_mod.get_for_tab(tabnr)
  local mr = ctx.mr
  local label = "!" .. tostring(mr.iid)
  local st = ai_state(session)
  local adapter = M.adapter(choice.provider)

  local cfg = M.cfg()
  local ignore_limits = opts.ignore_limits == true
  local provider, remote = ctx.provider, ctx.remote
  local base, head = mr.base_sha, mr.head_sha
  local run = {
    provider = choice.provider, model = choice.model, started = os.time(), phase = "checking",
    live = { log = { { at = os.time(), text = "checking " .. label } }, answer = "", text = "", tokens = {} },
  }
  -- The summary of the run before this one, for the model to continue from.
  local previous = previous_of(st, head)
  st.running = run
  st.err = nil
  redraw(tabnr)

  local function here() return state_mod.get_for_tab(tabnr) == session end
  local function current() return here() and st.running == run end

  -- A model can think for a minute without reporting anything: the AI
  -- panel's clock keeps going meanwhile, so the run is seen to be alive.
  local beat = vim.uv.new_timer()
  if beat then
    beat:start(1000, 1000, vim.schedule_wrap(function()
      if not current() then
        if not beat:is_closing() then beat:stop(); beat:close() end
        return
      end
      if session.panel and session.panel.mode == "ai" then redraw(tabnr) end
    end))
  end

  local function log(text)
    local entries = run.live.log
    if entries[#entries] and entries[#entries].text == text then return end
    entries[#entries + 1] = { at = os.time(), text = text }
  end

  ---A new stage: said in the log, and in the winbar of every panel mode.
  local function phase(name, text)
    run.phase = name
    log(text)
    redraw(tabnr)
  end

  -- The model reports many times a second. The AI panel follows at a
  -- readable pace; a panel showing something else is left alone (a redraw
  -- would move its cursor), it has the winbar marker.
  local function tick()
    if run.ticking then return end
    run.ticking = true
    vim.defer_fn(function()
      run.ticking = nil
      if not current() then return end
      if session.panel and session.panel.mode == "ai" then redraw(tabnr) end
    end, 250)
  end

  ---Progress from the adapter (|review-ai-adapter|), from any context.
  local function progress(ev)
    if type(ev) ~= "table" then return end
    vim.schedule(function()
      if not current() or run.phase ~= "reading" then return end
      local live = run.live
      if type(ev.status) == "string" and ev.status ~= "" then log(ev.status) end
      if ev.reset then live.answer = "" end
      if type(ev.answer) == "string" then live.answer = live.answer .. ev.answer end
      if type(ev.text) == "string" then
        -- A tail is enough; not cut inside a UTF-8 character.
        live.text = (live.text .. ev.text):sub(-4000):gsub("^[\128-\191]+", "")
      end
      if type(ev.tokens) == "table" then
        for key, value in pairs(ev.tokens) do
          if type(value) == "number" then live.tokens[key] = value end
        end
      end
      tick()
    end)
  end

  local function fail(msg, level)
    if st.running == run then st.running = nil end
    if not here() then return end
    st.err = msg
    redraw(tabnr)
    if level == vim.log.levels.WARN then notify_util.warn(msg) else notify_util.err(msg) end
  end

  local function cancelled()
    if not run.cancelled then return false end
    if st.running == run then st.running = nil end
    if here() then
      redraw(tabnr)
      notify_util.event("AI review of " .. label .. " cancelled")
    end
    return true
  end

  ---Saves what the model said: notes first, then the summary.
  local function save(result, info, seen)
    phase("saving", "saving the notes")
    local anchors = require("review.ai.anchors")
    local threads = seen.threads

    -- The MR as it was when the diff was read: a refresh may have put a
    -- newer one into the session's ctx since.
    local reviewed = { provider = provider, mr = mr }
    local todo, unanchored = {}, {}
    for _, item in ipairs(type(result.comments) == "table" and result.comments or {}) do
      local anchored, reason = anchors.resolve(reviewed, session.repo, item)
      if anchored then
        todo[#todo + 1] = {
          body = anchored.body,
          position = anchored.position,
          suggestion = anchored.suggestion,
          label = string.format("`%s:%d`", anchored.path, anchored.line),
        }
      else
        unanchored[#unanchored + 1] = anchors.describe(item, reason or "no line")
      end
    end

    local questions = {}
    for _, q in ipairs(type(result.questions) == "table" and result.questions or {}) do
      if type(q) == "string" and vim.trim(q) ~= "" then questions[#questions + 1] = vim.trim(q) end
    end

    -- Replies: each into the thread the model named, by the alias it was
    -- shown. One it was never shown has nowhere to go but the summary.
    for _, r in ipairs(type(result.replies) == "table" and result.replies or {}) do
      local body = type(r) == "table" and type(r.body) == "string" and vim.trim(r.body) or ""
      local alias = type(r) == "table" and type(r.thread) == "string" and vim.trim(r.thread):upper():match("T%d+") or ""
      local discussion = threads and threads.by_alias[alias] or nil
      if body == "" then
        -- nothing to say
      elseif not discussion then
        local lines = { string.format("- reply to `%s` (no such thread)", alias ~= "" and alias or "?") }
        for _, l in ipairs(vim.split(body, "\n", { plain = true })) do lines[#lines + 1] = "  " .. l end
        unanchored[#unanchored + 1] = lines
      elseif discussion.pending then
        -- The reviewer's own draft: it is edited, not answered. What the
        -- model has to say about it is for the reviewer.
        local lines = { string.format("- about your pending note `%s`", require("review.ai.threads").where(discussion)) }
        for _, l in ipairs(vim.split(body, "\n", { plain = true })) do lines[#lines + 1] = "  " .. l end
        unanchored[#unanchored + 1] = lines
      elseif not threads.can_reply[alias] then
        -- A published thread that takes no pending reply: on GitHub anything
        -- but an inline thread, where a "reply" would be appended to the
        -- review's public summary anyway. It joins the general questions.
        questions[#questions + 1] = body
      else
        todo[#todo + 1] = {
          body = body,
          reply_to = discussion,
          label = string.format("reply in `%s`", require("review.ai.threads").where(discussion)),
        }
      end
    end
    if provider.name == "github" and #questions > 0 then
      -- A GitHub review has one summary and no pending global comments:
      -- every position-less note is appended to that summary. One note, then.
      todo[#todo + 1] = { body = table.concat(questions, "\n\n"), label = "general questions" }
    else
      for _, q in ipairs(questions) do todo[#todo + 1] = { body = q, label = "general question" } end
    end

    -- The pending notes that are not this run's: the ones there were when
    -- it started and the ones written since (the reviewer keeps working
    -- while the model does). Completed just before the first note is saved.
    local before = vim.tbl_extend("force", {}, seen.pending, pending_ids(session.discussions))
    local was_active = session.review ~= nil and session.review.active == true
    local created, replied, failed = 0, 0, {}
    local suggested = 0 -- of `created`: the notes that carry a suggestion
    local omitted = threads and threads.omitted or {}

    local function finish()
      local skipped = run.skipped or {}
      local host, project, iid = mr_key(ctx)
      local doc = {
        meta = {
          provider = provider.name,
          host = host,
          project = project,
          scheme = tostring(remote.base_url or ""):match("^(https?)://"),
          iid = tostring(iid),
          head_sha = head,
          base_sha = base,
          ai_provider = run.provider,
          model = (info and info.model) or run.model or "default",
          created = os.date("%Y-%m-%d %H:%M"),
          notes_created = tostring(created),
          suggestions = tostring(suggested),
          replies_created = tostring(replied),
          -- The marks of earlier runs: a run that adds no note keeps them.
          note_ids = ids_to(st.note_ids),
          notes_failed = tostring(#failed),
          not_anchored = tostring(#unanchored),
          threads_read = threads and tostring(threads.shown) or nil,
          tokens_in = info and info.tokens and tostring(info.tokens.input) or nil,
          tokens_out = info and info.tokens and tostring(info.tokens.output) or nil,
          tokens_cached = info and info.tokens and tonumber(info.tokens.cached)
            and tostring(info.tokens.cached) or nil,
          cost_usd = info and tonumber(info.cost_usd) and string.format("%.2f", info.cost_usd) or nil,
          -- What was sent, to hold against the estimate made before the run.
          prompt_bytes = run.prompt_bytes and tostring(run.prompt_bytes) or nil,
        },
        body = document_body(result.summary, unanchored, failed, skipped, omitted),
      }
      local saved, save_err = store.save(doc)
      if st.running == run then st.running = nil end

      local parts = { plural(created, "pending note")
        .. (replied > 0 and (" and " .. plural(replied, "pending reply"):gsub("replys$", "replies")) or "") .. " saved" }
      if #failed > 0 then parts[#parts + 1] = #failed .. " not saved" end
      if #unanchored > 0 then parts[#parts + 1] = #unanchored .. " without a line" end
      local msg = string.format("AI review of %s: %s - the summary is in the AI panel.", label, table.concat(parts, ", "))
      if created + replied > 0 then
        msg = msg .. (was_active and " Nothing is public until you submit the review."
          or " Review mode is now on: nothing is public until you submit the review.")
      end
      if #failed > 0 then notify_util.warn(msg) else notify_util.event(msg) end
      if not saved then
        notify_util.warn("the AI summary could not be written to disk: " .. tostring(save_err))
      end

      if not here() then return end
      st.doc = doc
      redraw(tabnr)
      if created + replied == 0 then return end
      -- The new pending notes, told apart by what was not there before.
      controller().refresh_discussions(tabnr, function(discussions)
        if not here() or type(discussions) ~= "table" then return end
        for id in pairs(pending_ids(discussions)) do
          if not before[id] then st.note_ids[id] = true end
        end
        doc.meta.note_ids = ids_to(st.note_ids)
        if saved then store.save(doc) end
        redraw(tabnr, true)
      end)
    end

    local function create(i)
      local item = todo[i]
      if not item then return finish() end
      if not here() then
        -- The review was closed: stop adding notes to it. What was not
        -- saved is kept in the summary.
        for j = i, #todo do
          failed[#failed + 1] = { label = todo[j].label, body = todo[j].body, err = "the review was closed" }
        end
        return finish()
      end
      local answered = false
      local function done(ok, err)
        if answered then return end
        answered = true
        vim.schedule(function()
          if ok then
            if item.reply_to then replied = replied + 1 else created = created + 1 end
            if item.suggestion then suggested = suggested + 1 end
            -- The latch of review.review_mode, set like :ReviewStart sets
            -- it: from here on `c` / `s` / replies are held back too. Read
            -- from the session each time: a refresh swaps the table.
            if session.review then session.review.active = true end
          else
            failed[#failed + 1] = { label = item.label, body = item.body, err = tostring(err or "not accepted") }
          end
          create(i + 1)
        end)
      end
      local ok, err = pcall(provider.create_pending, remote, mr.iid, item.body, item.position,
        item.reply_to and { reply_to = item.reply_to } or {}, done)
      if not ok then done(false, err) end
    end

    if #todo == 0 or cfg.threads == false then return create(1) end
    -- Asked once more, so a note written in the browser meanwhile is not
    -- taken for one of the model's. Without an answer the session's own
    -- list has to do.
    provider.fetch_mr_discussions(remote, mr.iid, function(discussions)
      if type(discussions) == "table" then
        for id in pairs(pending_ids(discussions)) do before[id] = true end
      end
      create(1)
    end)
  end

  ---The model has answered.
  local function answered_by_model(result, err, info, seen)
    if not current() then return end
    if cancelled() then return end
    if type(result) ~= "table" then return fail("AI review failed: " .. tostring(err or "no answer")) end
    if type(result.summary) ~= "string" then
      return fail("AI review failed: the answer has no summary")
    end
    -- Has the MR moved while the model was reading?
    provider.fetch_mr_details(remote, mr.iid, function(fresh)
      if not current() then return end
      if type(fresh) == "table" and fresh.head_sha and fresh.head_sha ~= head then
        return fail(string.format(
          "%s got new commits while the AI review ran - its result was dropped, the lines no longer match. Reopen the review and run it again.",
          label), vim.log.levels.WARN)
      end
      save(result, info, seen)
    end)
  end

  ---The diff and the conversation are ready: ask the model.
  ---@param seen { threads: ReviewAiThreads|nil, pending: table }
  local function ask(diff, seen)
    if not current() then return end
    if cancelled() then return end
    if #diff.files == 0 then
      return fail(string.format("nothing to review in %s: %s left out (not selected, ai.exclude, binary or too large)",
        label, plural(#diff.skipped, "changed file")), vim.log.levels.WARN)
    end
    run.skipped = diff.skipped
    local request, perr = require("review.ai.prompt").build(M.prompt_input(ctx, session, {
      mr = mr,
      diff = diff,
      threads = seen.threads,
      previous = previous or false,
    }))
    if not request then return fail(perr or "could not build the prompt") end
    request.model = run.model
    request.target = require("review.ci").target(tabnr)
    request.on_progress = progress

    local encoded, schema = pcall(vim.json.encode, request.schema)
    run.prompt_bytes = #request.system + #request.prompt + (encoded and #schema or 0)
    -- A run nobody compared with the limits (no file picker): the diff was
    -- cut to its limit above; the cost has no file to drop, so it refuses.
    local cost_limit = tonumber(cfg.max_cost_usd)
    if not opts.checked and not ignore_limits and cost_limit and cost_limit > 0 then
      local estimate = require("review.ai.estimate").of({ provider = run.provider, model = run.model }, run.prompt_bytes)
      if estimate.cost_usd and estimate.cost_usd > cost_limit then
        return fail(string.format(
          "AI review of %s not started: its estimated cost (about $%.2f) is over ai.max_cost_usd ($%.2f) - choose the files with R in the AI panel, or raise the limit",
          label, estimate.cost_usd, cost_limit), vim.log.levels.WARN)
      end
    end
    if ignore_limits then log("the limits are ignored for this run") end

    log(string.format("diff: %s, %.0f kB%s", plural(#diff.files, "file"), diff.bytes / 1024,
      #diff.skipped > 0 and (", " .. plural(#diff.skipped, "file") .. " left out") or ""))
    if previous then
      log("continuing the review of " .. tostring(previous.created or "?")
        .. (previous.same_head and "" or " (written for " .. tostring(previous.head_sha or "?"):sub(1, 8) .. ")"))
    end
    phase("reading", "asking " .. run.provider .. (run.model and (" · " .. run.model) or ""))
    if #diff.skipped > 0 then
      notify_util.event(string.format("AI review of %s: %s left out (listed in the summary)",
        label, plural(#diff.skipped, "file")))
    end
    local once = false
    local function answer(result, err, info)
      if once then return end
      once = true
      vim.schedule(function() answered_by_model(result, err, info, seen) end)
    end
    local ok, cancel = pcall(adapter.run, request, answer)
    if not ok then return answer(nil, "ai adapter: " .. tostring(cancel)) end
    if type(cancel) == "function" then run.cancel = cancel end
  end

  -- Is the session still looking at the MR's head? A review of an old head
  -- would anchor its notes to lines that have moved.
  provider.fetch_mr_details(remote, mr.iid, function(fresh, ferr)
    if not current() then return end
    if cancelled() then return end
    if type(fresh) ~= "table" then
      return fail("AI review: could not check " .. label .. ": " .. tostring(ferr or "no answer"))
    end
    if fresh.state ~= "opened" then
      return fail(string.format("%s is %s: there is no review to add notes to", label, tostring(fresh.state)),
        vim.log.levels.WARN)
    end
    if fresh.head_sha and fresh.head_sha ~= head then
      return fail(label .. " has new commits since this review was opened - reopen the review, then run the AI review",
        vim.log.levels.WARN)
    end
    local function read_diff(seen)
      phase("diffing", "reading the diff")
      require("review.ai.diff").collect(session.repo, base, head, {
        exclude = cfg.exclude,
        max_bytes = (not ignore_limits) and cfg.max_diff_bytes or nil,
        selected = opts.selected,
      }, function(diff, derr)
        if not current() then return end
        if not diff then return fail("AI review: " .. tostring(derr)) end
        ask(diff, seen)
      end)
    end

    if cfg.threads == false then
      return read_diff({ threads = nil, pending = pending_ids(session.discussions) })
    end

    -- The conversation as it is on the forge right now: the session's copy
    -- may be hours old, and the replies written since are the point.
    phase("threads", "reading the notes of " .. label)
    provider.fetch_mr_discussions(remote, mr.iid, function(discussions, derr)
      if not current() then return end
      if cancelled() then return end
      if type(discussions) ~= "table" then
        return fail(string.format("AI review: could not read the notes of %s: %s (ai.threads = false reviews without them)",
          label, tostring(derr or "no answer")))
      end
      local threads_mod = require("review.ai.threads")
      local function build(me)
        if not current() then return end
        local threads = threads_mod.build(discussions, {
          provider_name = provider.name,
          author = mr.author_name,
          me = me,
          ai_note_ids = st.note_ids,
          max_bytes = (not ignore_limits) and cfg.max_threads_bytes or nil,
        })
        log(string.format("%s read (%d open)%s", plural(threads.shown, "thread"), threads.open,
          #threads.omitted > 0 and (", " .. #threads.omitted .. " left out: too much text") or ""))
        read_diff({ threads = threads, pending = pending_ids(discussions) })
      end
      -- Whose notes are the reviewer's: their pending notes say, else the
      -- forge is asked where the provider can.
      local me = threads_mod.reviewer(discussions)
      if me or type(provider.fetch_current_user) ~= "function" then return build(me) end
      local asked = false
      local ok = pcall(provider.fetch_current_user, remote, function(user)
        if asked then return end
        asked = true
        build(type(user) == "table" and user.username or nil)
      end)
      if not ok and not asked then asked = true; build(nil) end
    end)
  end)
end

---Cancels the AI review running in `tabnr` (default: the current tab). Too
---late once its notes are being saved.
---@param tabnr integer|nil
function M.cancel(tabnr)
  local st = M.get(tabnr)
  local run = st and st.running
  if not run then return notify_util.warn("no AI review is running") end
  if run.phase == "saving" then
    return notify_util.warn("the AI review is saving its notes - delete the ones you don't want from the Notes panel")
  end
  run.cancelled = true
  if run.cancel then
    pcall(run.cancel)
  else
    notify_util.progress("AI review: cancelling...")
  end
end

---The session in `tabnr` is closing: stop its run without a word.
---@param tabnr integer
function M.stop(tabnr)
  local session = state_mod.get_for_tab(tabnr)
  local run = session and session.ai and session.ai.running
  if not run then return end
  run.cancelled = true
  if run.cancel then pcall(run.cancel) end
end

return M
