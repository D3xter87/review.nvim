-- Bottom split holding the rotating panel: info | pipeline | commits | notes | ai.
-- One buffer, mode-specific render + buffer-local keymaps. The active mode is
-- stored in state.panel.mode; changing modes re-renders the buffer in place.
--
-- line_targets[i] = metadata for line i, used by mode-specific keymaps to act
-- on whatever the cursor is on (a commit sha, a discussion id, etc.).

local M = {}

local state_mod = require("review.state")
local config_mod = require("review.config")
local highlights = require("review.ui.highlights")
local discussion_util = require("review.util.discussion")
local panel_hl = require("review.ui.panel_highlights")
local markdown = require("review.ui.markdown")
local commit_preview = require("review.ui.commit_preview")
local git_log = require("review.git.log")
local ci = require("review.ci")
local ai = require("review.ai")

local FT = "review-panel"
-- The AI summary is a markdown document and gets a buffer of its own: this
-- filetype reads as markdown to treesitter, and a markdown renderer can be
-- told to draw it (|review-panel-ai|). Every other mode is rows of the
-- panel's own making and stays out of a renderer's way.
local FT_DOC = "review-ai"
pcall(vim.treesitter.language.register, "markdown", FT_DOC)

local TITLE = {
  commits = "Commits",
  info = "Info",
  notes = "Notes",
  pipeline = "Pipeline",
  ai = "AI",
}

-- Each hint entry is a { key, label } pair so the winbar can spell out what
-- each binding does (e.g. "<CR>:open  q:end review") rather than just listing
-- raw keys. build_winbar joins them with two spaces.
local HINTS = {
  commits = {
    { "<CR>", "open commit diff" },
    { "K",    "message" },
    { "h/[",  "prev mode" },
    { "l/]",  "next mode" },
    { "q",    "end review" },
  },
  info = {
    { "e/<CR>", "edit field" },
    { "K", "full value" },
    { "h/[", "prev mode" },
    { "l/]", "next mode" },
    { "q", "end review" },
  },
  notes = {
    { "<CR>", "jump to file" },
    { "a",    "reply" },
    { "c",    "new global note" },
    { "d",    "delete" },
    { "e",    "edit" },
    { "r",    "toggle resolve" },
    { "R",    "toggle resolve all" },
    { "s",    "cycle sort" },
    { "h/[",  "prev mode" },
    { "l/]",  "next mode" },
    { "q",    "end review" },
  },
}

-- Sort modes for the Notes panel. Cycled with `s`. Default = "status".
local SORT_ORDER = { "status", "file", "date", "author" }
local SORT_KEYS = {
  status = function(d)
    -- -1 = pending (your own unsent notes, always on top), 0 = unresolved,
    -- 1 = resolved, 2 = non-resolvable (informational)
    if d.pending then return -1 end
    if discussion_util.is_resolvable(d) then
      return discussion_util.is_resolved(d) and 1 or 0
    end
    return 2
  end,
  file = function(d)
    local pos = d.notes[1] and d.notes[1].position
    return (pos and (pos.new_path or pos.old_path)) or "~"  -- tilde sorts last
  end,
  date = function(d)
    local created = d.notes[1] and d.notes[1].created_at
    -- A pending note may carry no date at all (GitLab drafts): it is newer
    -- than anything published, not older.
    if d.pending and not created then return "9999" end
    return created or ""
  end,
  author = function(d)
    return (d.notes[1] and d.notes[1].author) or "~"
  end,
}

local function next_sort(mode)
  for i, m in ipairs(SORT_ORDER) do
    if m == mode then return SORT_ORDER[(i % #SORT_ORDER) + 1] end
  end
  return SORT_ORDER[1]
end

---Returns a stable, sorted COPY of `discussions` according to `mode`.
local function sort_discussions(discussions, mode)
  local key_fn = SORT_KEYS[mode] or SORT_KEYS.status
  local indexed = {}
  for i, d in ipairs(discussions) do indexed[i] = { i = i, d = d } end
  table.sort(indexed, function(a, b)
    local ka, kb = key_fn(a.d), key_fn(b.d)
    if ka == kb then return a.i < b.i end  -- stable secondary key
    if mode == "date" then return ka > kb end  -- newest first
    return ka < kb
  end)
  local out = {}
  for i, item in ipairs(indexed) do out[i] = item.d end
  return out
end

local function format_hints(entries)
  if not entries then return "q:end review" end
  local parts = {}
  for _, e in ipairs(entries) do
    table.insert(parts, e[1] .. ":" .. e[2])
  end
  return table.concat(parts, "  ")
end

-- Hooks injected by the controller / commands so this module stays UI-only.
M.hooks = {
  on_commit_open = nil,             -- fun(sha)
  on_section_edit = nil,            -- fun(section_id)  e.g. "title", "labels", ...
  on_comment_jump = nil,            -- fun(target)
  on_comment_delete = nil,          -- fun(target)
  on_comment_edit = nil,            -- fun(target)
  on_comment_reply = nil,           -- fun(target)         a
  on_comment_resolve_toggle = nil,  -- fun(target)         r
  on_comment_resolve_all = nil,     -- fun()               R
  on_global_comment = nil,          -- fun()
  on_review_start = nil,            -- fun()               P
  on_review_submit = nil,           -- fun()               S
  on_review_discard = nil,          -- fun()               X
  on_ai_run = nil,                  -- fun()               r (AI mode)
  on_ai_select = nil,               -- fun()               R (AI mode)
  on_ai_cancel = nil,               -- fun()               X (AI mode)
  on_close = nil,                   -- fun()
}

local function panel_state() return state_mod.state.panel end

---@return boolean changed  false when the buffer already held these rows
local function set_lines(lines)
  local p = panel_state()
  if not p.buf or not vim.api.nvim_buf_is_valid(p.buf) then return false end
  if vim.deep_equal(vim.api.nvim_buf_get_lines(p.buf, 0, -1, false), lines) then return false end
  vim.api.nvim_set_option_value("modifiable", true, { buf = p.buf })
  vim.api.nvim_buf_set_lines(p.buf, 0, -1, false, lines)
  vim.api.nvim_set_option_value("modifiable", false, { buf = p.buf })
  return true
end

---A buffer for the panel, with the keys every mode has:
---  q       close the panel (delegates to controller).
---  ] / [   cycle bottom panel mode forward / backward through
---  l / h   info -> pipeline -> commits -> notes -> info ... (h / l: the panel lines
---          don't need horizontal motion, the modes read as columns)
---They persist across mode switches because they aren't mode-specific
---(clear_buffer_keymaps doesn't touch them).
---@return integer buf
local function new_buf()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
  vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
  local opts = { buffer = buf, silent = true, noremap = true, nowait = true }
  vim.keymap.set("n", "q", function()
    if M.hooks.on_close then M.hooks.on_close() end
  end, opts)
  vim.keymap.set("n", "]", function() M.cycle_mode(1) end, opts)
  vim.keymap.set("n", "[", function() M.cycle_mode(-1) end, opts)
  vim.keymap.set("n", "l", function() M.cycle_mode(1) end, opts)
  vim.keymap.set("n", "h", function() M.cycle_mode(-1) end, opts)
  return buf
end

---What the panel's window always has, and whether the markup of markdown is
---hidden in it (Info, Notes and the AI summary). Set on every render: a markdown
---renderer changes the conceal options of the window it draws in and does
---not put them back for the next buffer.
---@param conceal boolean
local function set_win_options(conceal)
  local p = panel_state()
  if not p.win or not vim.api.nvim_win_is_valid(p.win) then return end
  local base = p.win_base or {}
  local function set(name, value)
    if value ~= nil then pcall(vim.api.nvim_set_option_value, name, value, { win = p.win }) end
  end
  set("wrap", false)
  set("number", false)
  set("relativenumber", false)
  set("cursorline", true)
  -- "nvc": the panel is read, not edited, so the cursor's row shows no
  -- markup either (and keeps its width).
  set("conceallevel", conceal and 2 or base.conceallevel)
  set("concealcursor", conceal and "nvc" or base.concealcursor)
end

---The panel's window shows a buffer of `kind`: "rows" (filetype
---review-panel) or "doc" (the AI summary, review-ai). The other one is
---replaced, not reused -- whatever attached itself to it (a markdown
---renderer, treesitter) goes with it, and nothing of it is left on the rows
---of another mode.
---@param kind "rows"|"doc"
local function use_buf(kind)
  local p = panel_state()
  if p.buf_kind == kind and p.buf and vim.api.nvim_buf_is_valid(p.buf) then return end
  if not p.win or not vim.api.nvim_win_is_valid(p.win) then return end
  local buf = new_buf()
  -- The document gets its filetype once its text is there (render_ai).
  if kind == "rows" then vim.api.nvim_set_option_value("filetype", FT, { buf = buf }) end
  p.buf, p.buf_kind = buf, kind
  p.line_targets = {}
  -- The buffer shown until now is wiped as it leaves the window.
  vim.api.nvim_win_set_buf(p.win, buf)
end

local function clear_buffer_keymaps()
  local p = panel_state()
  if not p.buf or not vim.api.nvim_buf_is_valid(p.buf) then return end
  -- K is the float of Commits and Info; L / o / O / B are the Pipeline
  -- panel's.
  for _, key in ipairs({ "<CR>", "d", "e", "c", "a", "r", "R", "s", "P", "S", "X", "K",
    "L", "o", "O", "B" }) do
    pcall(vim.api.nvim_buf_del_keymap, p.buf, "n", key)
  end
end

local function map(key, fn)
  local p = panel_state()
  vim.keymap.set("n", key, fn, { buffer = p.buf, silent = true, noremap = true, nowait = true })
end

local function current_target()
  local p = panel_state()
  if not p.win or not vim.api.nvim_win_is_valid(p.win) then return nil end
  local row = vim.api.nvim_win_get_cursor(p.win)[1]
  return p.line_targets[row]
end

-- ---------------------------------------------------------------- renderers

-- Commit subjects longer than this are cut with an ellipsis, so the author
-- and date behind them stay on screen (the panel doesn't wrap).
local SUBJECT_MAX = 72
-- Width of the first column: an 8-char short sha, or "all".
local ID_WIDTH = 8

---Lines for the commit float (`K`) of the row `t`: the full message + stat
---from the local repo, or what the API gave us when the commit isn't there.
---@param t table  line target ("all" | "commit")
---@return string[]|nil
local function commit_float_lines(t)
  local s = state_mod.state
  local mr = s.mr
  if t.kind == "all" then
    local lines = s.repo and mr and git_log.describe(s.repo, nil, mr.base_sha, mr.head_sha)
    if not lines then return nil end
    table.insert(lines, 1, t.subject)
    table.insert(lines, 2, "")
    return lines
  end
  if t.kind ~= "commit" then return nil end
  local lines = s.repo and git_log.describe(s.repo, t.sha)
  if lines then return lines end
  local c = t.commit or {}
  return {
    "commit " .. (t.sha or "?"),
    "Author: " .. (c.author_name or "?"),
    "Date:   " .. (c.created_at or "?"),
    "",
    "    " .. (c.title or ""),
    "",
    "(commit is not in the local repository: no message body / stat)",
  }
end

-- One row per thing the MR consists of, laid out like diffview's file
-- history so the panel reads like the rest of the tab:
--
--   all       6 files | 120 34 | !42 all changes: 2 commits  feat -> main
--   a1b2c3d4  3 files |  18  7 | (HEAD -> feat) fix: subject…  author, 2 hours ago
--
-- The sha / subject / author come from the provider; stats, refs and the
-- relative date from the local repo (state.commit_info, loaded async by the
-- controller) — until / unless they arrive the columns show "-" and the date
-- falls back to the API's.
local function render_commits()
  local p = panel_state()
  p.line_targets = {}
  local commits = state_mod.state.commits or {}
  local mr = state_mod.state.mr
  local info = state_mod.state.commit_info or { by_sha = {} }
  local lines = {}
  if #commits == 0 then
    table.insert(lines, "(no commits)")
    set_lines(lines)
    panel_hl.clear(p.buf)
    clear_buffer_keymaps()
    return
  end

  local rows = {}
  if mr then
    local subject = string.format("!%s all changes: %d commit%s",
      tostring(mr.iid), #commits, #commits == 1 and "" or "s")
    table.insert(rows, {
      id = "all", id_hl = "ReviewCommitAll",
      stats = info.all,
      subject = subject,
      meta = (mr.source_branch or "?") .. " → " .. (mr.target_branch or "?"),
      target = { kind = "all", subject = subject },
    })
  end
  for _, c in ipairs(commits) do
    local short = c.short_id or (c.id and c.id:sub(1, ID_WIDTH)) or "????????"
    local extra = (c.id and info.by_sha[c.id]) or {}
    local date = extra.date or (c.created_at and c.created_at:sub(1, 10))
    table.insert(rows, {
      id = short, id_hl = "ReviewSha",
      stats = extra.stats,
      refs = extra.refs,
      subject = c.title or "",
      meta = (c.author_name or "?") .. (date and (", " .. date) or ""),
      target = { kind = "commit", sha = c.id, short = short, commit = c },
    })
  end

  local w_files, w_adds, w_dels = 1, 1, 1
  for _, r in ipairs(rows) do
    if r.stats then
      w_files = math.max(w_files, #tostring(r.stats.files))
      w_adds = math.max(w_adds, #tostring(r.stats.adds))
      w_dels = math.max(w_dels, #tostring(r.stats.dels))
    end
  end
  local function lpad(value, width)
    return string.rep(" ", math.max(width - #value, 0)) .. value
  end

  local marks = {}
  for i, r in ipairs(rows) do
    local text = ""
    local function add(str, group)
      if group then table.insert(marks, { i - 1, #text, #text + #str, group }) end
      text = text .. str
    end

    add(r.id .. string.rep(" ", math.max(ID_WIDTH - #r.id, 0)), r.id_hl)
    if r.stats then
      local n = r.stats.files
      add("  " .. lpad(tostring(n), w_files) .. (n == 1 and " file " or " files"), "ReviewCommitFiles")
      add(" | ", "ReviewCommitSep")
      add(lpad(tostring(r.stats.adds), w_adds), "ReviewCommitAdd")
      add(" ")
      add(lpad(tostring(r.stats.dels), w_dels), "ReviewCommitDel")
    else
      add("  " .. lpad("-", w_files) .. "      ", "ReviewCommitSep")
      add(" | ", "ReviewCommitSep")
      add(lpad("-", w_adds) .. " " .. lpad("-", w_dels), "ReviewCommitSep")
    end
    add(" | ", "ReviewCommitSep")
    if r.refs then add("(" .. r.refs .. ") ", "ReviewCommitRef") end
    local subject = r.subject
    if vim.fn.strchars(subject) > SUBJECT_MAX then
      subject = vim.fn.strcharpart(subject, 0, SUBJECT_MAX - 1) .. "…"
    end
    add(subject, "ReviewCommitSubject")
    if r.meta then add("  " .. r.meta, "ReviewCommitMeta") end

    table.insert(lines, text)
    p.line_targets[#lines] = r.target
  end

  set_lines(lines)
  panel_hl.clear(p.buf)
  panel_hl.apply_marks(p.buf, marks)
  clear_buffer_keymaps()
  map("<CR>", function()
    local t = current_target()
    if not t then return end
    if t.kind == "commit" and t.sha and M.hooks.on_commit_open then
      M.hooks.on_commit_open(t.sha)
    elseif t.kind == "all" then
      -- The session's own diff IS "all changes": go to its file list.
      pcall(vim.cmd, "DiffviewFocusFiles")
    end
  end)
  -- K: full commit message + stat in a float; K again steps into it.
  map("K", function()
    if commit_preview.enter() then return end
    local t = current_target()
    local float_lines = t and commit_float_lines(t)
    if float_lines then commit_preview.open(float_lines, p.win) end
  end)
end

local function format_seconds(s)
  s = tonumber(s) or 0
  if s <= 0 then return "0" end
  local hours = math.floor(s / 3600)
  local mins = math.floor((s % 3600) / 60)
  if hours > 0 and mins > 0 then return string.format("%dh %dm", hours, mins) end
  if hours > 0 then return string.format("%dh", hours) end
  return string.format("%dm", mins)
end

-- Compact "approved (1/2)" / "approved (3)" / "not approved" string.
-- Returns nil when the provider hasn't populated mr.approval (info skipped).
-- Who approved, and under which rule, is the Approvals section's job.
local function format_approval(ap)
  if not ap then return nil end
  local count = #(ap.approved_by or {})
  if count == 0 then return "not approved" end
  if ap.required and ap.required > 0 then
    return string.format("approved (%d/%d)", count, ap.required)
  end
  return string.format("approved (%d)", count)
end

-- The provider's own answer to "are the approvals enough?": GitLab's
-- `approved` (rules satisfied) or GitHub's review decision. The count alone
-- can't tell -- approvals that satisfy no rule are counted too. nil when the
-- provider gave no verdict (the header then goes by the count).
---@return boolean|nil
local function approval_verdict(ap)
  if not ap then return nil end
  if ap.approved ~= nil then return ap.approved == true end
  if ap.decision then return ap.decision == "APPROVED" end
  return nil
end

-- Map detailed_merge_status / merge_status into a one-token blocker label.
-- detailed_merge_status (GitLab) is the most precise; fall back to the older
-- merge_status / has_conflicts when it's not populated.
local READY_LABELS = {
  mergeable                = "ready to merge",
  ci_must_pass             = "needs pipeline",
  ci_still_running         = "needs pipeline",
  discussions_not_resolved = "unresolved threads",
  draft_status             = "draft",
  not_approved             = "needs approval",
  conflict                 = "conflicts",
  need_rebase              = "needs rebase",
  not_open                 = nil,  -- state line already conveys this
}

local function format_ready(mr)
  local d = mr.detailed_merge_status
  if d and READY_LABELS[d] ~= nil then return READY_LABELS[d] end
  if mr.has_conflicts then return "conflicts" end
  if mr.merge_status == "can_be_merged" then return "ready to merge" end
  if mr.merge_status == "cannot_be_merged" then return "not mergeable" end
  if mr.merge_status == "checking" then return "checking..." end
  return nil
end

-- Is the MR armed to merge itself once the pipeline / required checks pass?
-- Providers normalise this into mr.auto_merge = { enabled, strategy, set_by };
-- state that predates the field falls back to the flag the watcher uses.
local function auto_merge_enabled(mr)
  if mr.auto_merge then return mr.auto_merge.enabled == true end
  return mr.merge_when_pipeline_succeeds == true
end

local function plural(n, word)
  return ("%d %s%s"):format(n, word, n == 1 and "" or "s")
end

---The Target branch line on how the MR stands against its target:
---"✓ up to date with main", "⚠ 12 commits behind main · merges cleanly",
---"⚠ 3 commits behind main · conflicts - :ReviewRebase". A count git could
---not give (nil) leaves its part out. Exposed for tests.
---@param stats ReviewDivergence|nil  nil: still counting
---@param target string
---@param need_rebase boolean  the forge refuses to merge before a rebase
---@return { text: string, hl: string }
function M._divergence_line(stats, target, need_rebase)
  if not stats then
    return { text = ("checking against origin/%s…"):format(target), hl = "ReviewMuted" }
  end
  local behind, parts = stats.behind, {}
  if behind and behind > 0 then
    table.insert(parts, ("%s behind %s"):format(plural(behind, "commit"), target))
  elseif behind == 0 then
    table.insert(parts, "up to date with " .. target)
  end
  if stats.conflicts then
    table.insert(parts, "conflicts - :ReviewRebase")
  elseif stats.conflicts == false and behind and behind > 0 then
    table.insert(parts, "merges cleanly")
  end
  if need_rebase then table.insert(parts, "rebase required") end

  local suffix = stats.fetch_failed and "  (origin not refreshed)" or ""
  if #parts == 0 then
    return { text = ("(could not compare with origin/%s)"):format(target) .. suffix, hl = "ReviewMuted" }
  end
  local warn = stats.conflicts or need_rebase or (behind and behind > 0)
  return {
    text = (warn and "⚠ " or "✓ ") .. table.concat(parts, " · ") .. suffix,
    hl = warn and "ReviewApprovalMissing" or "ReviewApprovalOk",
  }
end

---The divergence line of the session's MR, or nil when there is none to
---show (closed MR, no local repo).
---@param mr table
---@return { text: string, hl: string }|nil
local function divergence_line(mr)
  local d = state_mod.state.divergence
  if not d or not mr.target_branch or mr.target_branch == "" then return nil end
  -- A count for another target / head (re-pointed, pushed) is not shown.
  local current = d.stats and d.target == mr.target_branch and d.head == mr.head_sha
  return M._divergence_line(current and d.stats or nil, mr.target_branch,
    mr.detailed_merge_status == "need_rebase")
end

local function user_display(u)
  if not u then return "?" end
  if u.name and u.name ~= u.username then
    return string.format("@%s (%s)", u.username or "?", u.name)
  end
  return "@" .. (u.username or "?")
end

---"@a," "@b," "@c" for a field's value -- `full`: "@a (Name)," -- or
---"(none)".
local function user_tokens(users, full)
  local tokens = {}
  for _, u in ipairs(users or {}) do
    table.insert(tokens, full and user_display(u) or ("@" .. (u.username or "?")))
  end
  if #tokens == 0 then return { "(none)" } end
  for i = 1, #tokens - 1 do tokens[i] = tokens[i] .. "," end
  return tokens
end

---The words of `text`, as tokens.
local function words(text)
  return vim.split(text or "", "%s+", { trimempty = true })
end

-- ------------------------------------------------------ Approvals section

-- Never narrower than this, whatever the window or `panel.text_width` say.
local MIN_TEXT_WIDTH = 40

-- Cells a line may take: what the panel (which doesn't wrap) has room for,
-- and no more than `panel.text_width` -- a line as long as a wide screen is
-- hard to read. Info, Notes and AI break their text to it.
local function panel_text_width()
  local p = panel_state()
  local width = 80
  if p and p.win and vim.api.nvim_win_is_valid(p.win) then
    local info = vim.fn.getwininfo(p.win)[1]
    local room = vim.api.nvim_win_get_width(p.win) - (info and info.textoff or 0)
    if room >= MIN_TEXT_WIDTH then width = room end
  end
  local panel = config_mod.get().panel
  local cap = math.floor(tonumber(type(panel) == "table" and panel.text_width) or 0)
  if cap > 0 then width = math.min(width, math.max(cap, MIN_TEXT_WIDTH)) end
  return width
end

---"@a," "@b," "@c" (plus `extra` as a last item); "(none)" when empty.
local function name_tokens(names, extra)
  local tokens = {}
  for _, name in ipairs(names or {}) do table.insert(tokens, "@" .. name) end
  if extra then table.insert(tokens, extra) end
  if #tokens == 0 then return { "(none)" } end
  for i = 1, #tokens - 1 do tokens[i] = tokens[i] .. "," end
  return tokens
end

---`label` followed by `tokens`, broken into lines of at most `width` cells;
---continuation lines are indented to where the first token starts. A list
---of forty names would otherwise disappear past the panel's right edge.
---
---A token is a string or `{ text, group }`: one with a highlight group comes
---back as a span. A token is never split. "\n" starts a new line; "" only
---widens the gap to the next token by a space.
---@param label string
---@param tokens (string|{ [1]: string, [2]: string|nil })[]
---@param width integer
---@return string[] lines
---@return { [1]: integer, [2]: integer, [3]: integer, [4]: string }[] spans
---  { line (1-based, in `lines`), start byte, end byte (exclusive), group }
local function wrap_tokens(label, tokens, width)
  local cells = vim.fn.strdisplaywidth
  local indent = string.rep(" ", cells(label))
  local out, spans, cur, fresh = {}, {}, label, true
  for _, token in ipairs(tokens) do
    local text, group = token, nil
    if type(token) == "table" then text, group = token[1], token[2] end
    if text == "\n" then
      table.insert(out, cur)
      cur, fresh = indent, true
    else
      if not fresh and cells(cur) + 1 + cells(text) > width then
        -- A gap that was widened for a token that moved on: not left behind.
        table.insert(out, (cur:gsub("%s+$", "")))
        cur, fresh = indent, true
      end
      if not fresh then cur = cur .. " " end
      if group then table.insert(spans, { #out + 1, #cur, #cur + #text, group }) end
      cur = cur .. text
      fresh = false
    end
  end
  table.insert(out, cur)
  return out, spans
end

---As many of `names` as fit in `avail` cells -- "@a, @b" -- the rest as
---"+N"; `extra` is a last item that is not a user ("anyone"). The first one
---is always shown.
local function fit_names(names, extra, avail)
  local cells = vim.fn.strdisplaywidth
  local items = {}
  for _, name in ipairs(names or {}) do table.insert(items, "@" .. name) end
  if extra then table.insert(items, extra) end
  if #items == 0 then return "(none)" end
  local text, shown = "", 0
  for i, item in ipairs(items) do
    local piece = (i > 1 and ", " or "") .. item
    local left = #items - i
    local reserve = left > 0 and cells(" +" .. left) or 0
    if i > 1 and cells(text .. piece) + reserve > avail then break end
    text, shown = text .. piece, i
  end
  local more = #items - shown
  return text .. (more > 0 and (" +" .. more) or "")
end

---`list` without the names in `drop`.
local function names_except(list, drop)
  local skip, out = {}, {}
  for _, name in ipairs(drop or {}) do skip[name] = true end
  for _, name in ipairs(list or {}) do
    if not skip[name] then table.insert(out, name) end
  end
  return out
end

local DECISION_LABELS = {
  APPROVED          = "approved",
  CHANGES_REQUESTED = "changes requested",
  REVIEW_REQUIRED   = "review required",
}

---Who approved and what is still required, in full -- the `K` float of the
---Approvals field. With per-rule state (GitLab Premium) one block per rule:
---`[x]` satisfied / `[ ]` not / `[-]` optional, who approved under it, and
----- while it is open -- who else may. Otherwise the plain list of
---approvers plus whatever the provider says about the requirement.
---@return string[]
local function approval_lines(ap, width)
  local out = {}
  local function add(lines) vim.list_extend(out, lines) end

  local rules = ap.rules
  if rules and #rules > 0 then
    local counted = {}
    for _, rule in ipairs(rules) do
      vim.list_extend(counted, rule.approved_by or {})
      local name = rule.name .. (rule.type == "code_owner" and " (code owner)" or "")
      local given = #(rule.approved_by or {})
      if (rule.required or 0) <= 0 then
        add({ ("[-] %s  optional"):format(name) })
      else
        add({ ("[%s] %s  %d/%d"):format(rule.approved and "x" or " ", name, given, rule.required) })
      end
      if given > 0 then
        add((wrap_tokens("    approved: ", name_tokens(rule.approved_by), width)))
      end
      -- Who can still approve only matters while the rule is open.
      if not rule.approved or (rule.required or 0) <= 0 then
        local left = names_except(rule.eligible, rule.approved_by)
        local extra = rule.hidden_groups and "members of hidden groups" or nil
        if #left == 0 and not extra and rule.type == "any_approver" then extra = "anyone" end
        if #left > 0 or extra then
          add((wrap_tokens("    eligible: ", name_tokens(left, extra), width)))
        end
      end
    end
    -- Approvals that satisfy no rule: counted in the header, required by nobody.
    local also = names_except(ap.approved_by, counted)
    if #also > 0 then
      add((wrap_tokens("Also approved: ", name_tokens(also), width)))
    end
    return out
  end

  add((wrap_tokens("Approved by: ", name_tokens(ap.approved_by), width)))
  if ap.changes_requested_by and #ap.changes_requested_by > 0 then
    add((wrap_tokens("Changes requested by: ", name_tokens(ap.changes_requested_by), width)))
  end
  -- nil = the provider doesn't say (GitHub); 0 = approvals are optional.
  if ap.required then
    add({ "Required: " .. (ap.required > 0 and tostring(ap.required) or "none") })
  end
  if ap.decision then
    add({ "Review decision: " .. (DECISION_LABELS[ap.decision] or ap.decision:lower()) })
  end
  return out
end

---The same, as the rows of the Info field: token lists (see wrap_tokens),
---one per row. A rule takes one row whatever the number of people in it --
---the names that do not fit in `avail` cells become "+N" (`K` has them
---all) -- so that a handful of rules cannot push the fields below them out
---of the panel. Without rules it is one run of text: `approved: @a, @b ·
---required: 2`, with whatever else the provider says about the requirement.
---@param ap table
---@param avail integer  cells of the value column
---@return table[]
local function approval_rows(ap, avail)
  local cells = vim.fn.strdisplaywidth
  local rows = {}

  local rules = ap.rules
  if rules and #rules > 0 then
    local counted = {}
    for _, rule in ipairs(rules) do
      vim.list_extend(counted, rule.approved_by or {})
      local name = rule.name .. (rule.type == "code_owner" and " (code owner)" or "")
      local given = #(rule.approved_by or {})
      local optional = (rule.required or 0) <= 0
      local head, group
      if optional then
        head, group = ("[-] %s  optional"):format(name), "ReviewMuted"
      elseif rule.approved then
        head, group = ("[x] %s  %d/%d"):format(name, given, rule.required), "ReviewApprovalOk"
      else
        head, group = ("[ ] %s  %d/%d"):format(name, given, rule.required), "ReviewApprovalMissing"
      end
      local row = { { head, group } }
      local left = avail - cells(head)
      local function part(label, names, extra)
        local text = label .. fit_names(names, extra, left - 2 - cells(label))
        table.insert(row, "")
        table.insert(row, text)
        left = left - 2 - cells(text)
      end
      -- Who can still approve only matters while the rule is open.
      local open, extra = {}, nil
      if not rule.approved or optional then
        open = names_except(rule.eligible, rule.approved_by)
        extra = rule.hidden_groups and "members of hidden groups" or nil
        if #open == 0 and not extra and rule.type == "any_approver" then extra = "anyone" end
      end
      local has_open = #open > 0 or extra ~= nil
      if given > 0 then
        -- Leave the eligible list room for a name of its own.
        local keep = has_open and math.floor(left / 2) or 0
        left = left - keep
        part("approved: ", rule.approved_by)
        left = left + keep
      end
      if has_open then part("eligible: ", open, extra) end
      table.insert(rows, row)
    end
    -- Approvals that satisfy no rule: counted in the header, required by nobody.
    local also = names_except(ap.approved_by, counted)
    if #also > 0 then
      local label = "Also approved: "
      table.insert(rows, { label .. fit_names(also, nil, avail - cells(label)) })
    end
    return rows
  end

  local row = { "approved:" }
  vim.list_extend(row, name_tokens(ap.approved_by))
  if ap.changes_requested_by and #ap.changes_requested_by > 0 then
    table.insert(row, "·")
    table.insert(row, { "changes requested:", "ReviewApprovalMissing" })
    vim.list_extend(row, name_tokens(ap.changes_requested_by))
  end
  -- nil = the provider doesn't say (GitHub); 0 = approvals are optional.
  if ap.required then
    table.insert(row, "·")
    table.insert(row, "required: " .. (ap.required > 0 and tostring(ap.required) or "none"))
  end
  if ap.decision then
    table.insert(row, "·")
    table.insert(row, "decision:")
    table.insert(row, {
      DECISION_LABELS[ap.decision] or ap.decision:lower(),
      ap.decision == "APPROVED" and "ReviewApprovalOk" or "ReviewApprovalMissing",
    })
  end
  return { row }
end

-- The tracker issue of the MR's source branch, when tracker.nvim is
-- installed (soft dependency: nothing breaks without it).
-- key → { status, summary, at (os.time of the fetch), fetching }.
local tracker_issues = {}
local TRACKER_FRESH = 30 -- seconds an issue's status counts as current

local function info_visible()
  local p = panel_state()
  return p and p.mode == "info" and p.buf and vim.api.nvim_buf_is_valid(p.buf)
end

---Fetch `key` again; the Info panel re-renders when it arrives.
local function tracker_fetch(tracker, key)
  local entry = tracker_issues[key] or {}
  if entry.fetching then return end
  entry.fetching = true
  tracker_issues[key] = entry
  tracker.get_issue(key, function(issue)
    tracker_issues[key] = {
      status = issue and issue.status and issue.status.name or entry.status or "?",
      summary = issue and issue.summary or entry.summary or "(not found)",
      at = os.time(),
    }
    if info_visible() then M.refresh() end
  end)
end

-- A change made through tracker.nvim (status, assignee, edit, …) shows at
-- once: its events carry the issue key.
pcall(vim.api.nvim_create_autocmd, "User", {
  group = vim.api.nvim_create_augroup("ReviewTrackerIssue", { clear = true }),
  pattern = { "TrackerTransitioned", "TrackerIssueUpdated", "TrackerAssigned", "TrackerBranchCreated" },
  callback = function(ev)
    local key = type(ev.data) == "table" and ev.data.key
    if key and tracker_issues[key] then
      tracker_issues[key].at = 0 -- stale: fetched again on the next render
      if info_visible() then M.refresh() end
    end
  end,
})

local tracker_issue

-- Changes made in Jira's web UI: checked when you come back to Neovim or to
-- the panel (a stale entry is fetched; the panel re-renders only when it
-- arrives, so the cursor stays put meanwhile).
pcall(vim.api.nvim_create_autocmd, { "FocusGained", "BufEnter" }, {
  group = "ReviewTrackerIssue",
  callback = function(ev)
    if not info_visible() then return end
    local p = panel_state()
    if ev.event == "BufEnter" and ev.buf ~= p.buf then return end
    local mr = state_mod.state.mr
    if mr then tracker_issue(mr.source_branch) end
  end,
})

---Key and last known details; a stale or missing entry is (re)fetched in
---the background while the old values stay on screen.
---@return string|nil key, { status: string, summary: string }|nil details
function tracker_issue(branch)
  local ok, tracker = pcall(require, "tracker.api")
  if not ok or not branch or branch == "" then return nil end
  local key_ok, key = pcall(tracker.current_issue_key, { branch = branch })
  if not key_ok or not key then return nil end
  local entry = tracker_issues[key]
  if not entry or (entry.at or 0) + TRACKER_FRESH < os.time() then tracker_fetch(tracker, key) end
  entry = tracker_issues[key]
  return key, entry and entry.status and entry or nil
end

-- ------------------------------------------------------ Pipeline (review.ci)

-- Failed job names listed in the one-line summary before "+N".
local FAILED_NAMES_MAX = 4

---"✗ failed  ·  12/15 ok  ·  1 running  ·  failed: build, lint" -- the
---pipeline in one line, and the byte length of its "icon status" head (the
---part coloured by status).
---@param p table  normalized pipeline (review.ci)
---@return string text, integer head_len
local function ci_summary(p)
  local head = ci.icon(p.status) .. " " .. (p.status == "none" and "no pipeline" or p.status)
  local parts = { head }
  local c = p.counts or ci.counts(p.jobs)
  if c.total > 0 then table.insert(parts, ("%d/%d ok"):format(c.succeeded, c.total)) end
  if c.running > 0 then table.insert(parts, ("%d running"):format(c.running)) end
  if #c.failed_names > 0 then
    local names = vim.list_slice(c.failed_names, 1, FAILED_NAMES_MAX)
    local more = #c.failed_names - #names
    table.insert(parts, "failed: " .. table.concat(names, ", ") .. (more > 0 and (" +" .. more) or ""))
  end
  return table.concat(parts, "  ·  "), #head
end

---Body of the Info "Pipeline" field: { text, hl, hl_end } rows.
---@return { text: string, hl: string|nil, hl_end: integer|nil }[]
local function ci_info_lines()
  local state = ci.get()
  if not state then return {} end
  local p = state.pipeline
  if not p then
    if state.err then return { { text = "(error: " .. state.err .. ")", hl = "ReviewCiFailed" } } end
    return { { text = "(loading…)", hl = "ReviewMuted" } }
  end
  local text, head_len = ci_summary(p)
  local out = { { text = text, hl = ci.hl(p.status), hl_end = head_len } }
  if state.err then
    table.insert(out, { text = "(last refresh failed: " .. state.err .. ")", hl = "ReviewMuted" })
  end
  return out
end

local function format_duration(secs)
  if type(secs) ~= "number" or secs <= 0 then return "" end
  secs = math.floor(secs + 0.5)
  if secs < 60 then return secs .. "s" end
  if secs < 3600 then return ("%dm%02ds"):format(math.floor(secs / 60), secs % 60) end
  return ("%dh%02dm"):format(math.floor(secs / 3600), math.floor(secs % 3600 / 60))
end

---Display width of `s` padded with spaces to `width` cells.
local function pad(s, width)
  local w = vim.fn.strdisplaywidth(s)
  if w >= width then return s end
  return s .. string.rep(" ", width - w)
end

---Hints of the Pipeline mode: only the keys the adapter can serve.
local function pipeline_hints()
  local caps = ci.capabilities()
  local out = {}
  if caps.run then table.insert(out, { "<CR>", "retry/play/cancel" }) end
  table.insert(out, { "L", caps.log and "log" or "job page" })
  table.insert(out, { "o", "job page" })
  table.insert(out, { "O", "pipeline page" })
  if caps.open then table.insert(out, { "B", caps.name }) end
  table.insert(out, { "r", "refresh" })
  table.insert(out, { "h/[", "prev mode" })
  table.insert(out, { "l/]", "next mode" })
  table.insert(out, { "q", "end review" })
  return out
end

local function render_pipeline()
  local p = panel_state()
  p.line_targets = {}
  local lines, marks = {}, {}
  local function mark(group, s, e)
    table.insert(marks, { #lines - 1, s, e, group })
  end

  local state = ci.get() or {}
  local pipeline = state.pipeline

  if not pipeline then
    if state.err then
      table.insert(lines, "(error: " .. state.err .. ")")
      mark("ReviewCiFailed", 0, #lines[#lines])
    else
      table.insert(lines, "(loading…)")
      mark("ReviewMuted", 0, #lines[#lines])
    end
  else
    local text, head_len = ci_summary(pipeline)
    local extra = {}
    if pipeline.sha then table.insert(extra, tostring(pipeline.sha):sub(1, 8)) end
    if pipeline.label then table.insert(extra, pipeline.label) end
    if #extra > 0 then text = text .. "  ·  " .. table.concat(extra, "  ") end
    table.insert(lines, text)
    p.line_targets[#lines] = { kind = "ci_header" }
    mark(ci.hl(pipeline.status), 0, head_len)

    if state.err then
      table.insert(lines, "(last refresh failed: " .. state.err .. ")")
      mark("ReviewMuted", 0, #lines[#lines])
    end

    if #pipeline.jobs == 0 then
      if pipeline.status ~= "none" then
        table.insert(lines, "")
        table.insert(lines, "(no job details - O opens the pipeline; a CI plugin can add jobs, see :h review-ci)")
        mark("ReviewMuted", 0, #lines[#lines])
      end
    else
      -- Stages in order of first appearance, jobs in the adapter's order.
      local stages, by_stage = {}, {}
      for _, job in ipairs(pipeline.jobs) do
        local stage = job.stage or "jobs"
        if not by_stage[stage] then
          by_stage[stage] = {}
          table.insert(stages, stage)
        end
        table.insert(by_stage[stage], job)
      end
      local name_w, status_w = 0, 0
      for _, job in ipairs(pipeline.jobs) do
        name_w = math.max(name_w, vim.fn.strdisplaywidth(job.name or "?"))
        status_w = math.max(status_w, #job.status)
      end
      name_w = math.min(name_w, 48)

      for _, stage in ipairs(stages) do
        table.insert(lines, "")
        table.insert(lines, string.format("── %s ──", stage))
        p.line_targets[#lines] = { kind = "ci_stage", stage = stage }
        mark("ReviewSectionHeader", 0, #lines[#lines])
        for _, job in ipairs(by_stage[stage]) do
          local icon = ci.icon(job.status)
          local name = job.name or "?"
          if vim.fn.strdisplaywidth(name) > name_w then
            name = vim.fn.strcharpart(name, 0, name_w - 1) .. "…"
          end
          local prefix = "  " .. icon .. " " .. pad(name, name_w) .. "  "
          local row = prefix .. pad(job.status, status_w)
          local status_s = #prefix
          local status_e = #row
          local dur = format_duration(job.duration)
          if dur ~= "" then row = row .. "  " .. pad(dur, 7) else row = row .. "  " .. pad("", 7) end
          local action_s
          if job.action then
            action_s = #row + 2
            row = row .. "  [" .. (job.action_label or job.action) .. "]"
          end
          table.insert(lines, (row:gsub("%s+$", "")))
          p.line_targets[#lines] = { kind = "ci_job", job = job }
          local group = ci.hl(job.status)
          mark(group, 2, 2 + #icon)
          mark(group, status_s, status_e)
          if action_s then mark("ReviewMuted", action_s, #lines[#lines]) end
        end
      end
    end
  end

  set_lines(lines)
  panel_hl.clear(p.buf)
  panel_hl.apply_marks(p.buf, marks)

  clear_buffer_keymaps()
  local function job_here()
    local t = current_target()
    return t and t.kind == "ci_job" and t.job or nil
  end
  local tabnr = vim.api.nvim_get_current_tabpage()
  map("<CR>", function()
    local job = job_here()
    if job then ci.run(tabnr, job) end
  end)
  map("L", function()
    local job = job_here()
    if job then ci.log(tabnr, job) end
  end)
  map("o", function()
    local job = job_here()
    if job then ci.open_url(job.web_url, job.name or "job") end
  end)
  map("O", function()
    local st = ci.get(tabnr)
    ci.open_url(st and st.pipeline and st.pipeline.web_url, "the pipeline")
  end)
  map("B", function() ci.open(tabnr) end)
  map("r", function() ci.fetch(tabnr) end)
end

-- ------------------------------------------------------------- Info panel
--
-- One row per field, in two columns like the plugin's dialogs:
--
--   !42  •  by @alice  •  feat → main  •  opened  •  approved (1/2)
--   Title          Login form: validate e-mail before submit
--   Target branch  main ⚠ 12 commits behind main · merges cleanly
--   Approvals      [x] Backend  1/1  approved: @alice
--                  [ ] Security  0/1  eligible: @bob, @carol
--   Labels         backend, bug
--
--   ── Description ──
--   the description, wrapped to the panel
--
-- so a dozen rows show every field at once; only the description, which has
-- no length to speak of, runs below the fold. A value too long for its row
-- continues under itself. Every row carries its field's `section`, which is
-- what `e` edits, and `full`, what `K` shows.

-- Fields in the order they are drawn, so the label column has one width
-- whichever of them the MR has.
local INFO_LABELS = {
  "Title", "Target branch", "Pipeline", "Approvals", "Issue", "Draft", "Assignees", "Reviewers",
  "Labels", "Milestone", "Estimate", "Spent time", "Participants", "Description",
}
local LABEL_WIDTH = 0
for _, label in ipairs(INFO_LABELS) do LABEL_WIDTH = math.max(LABEL_WIDTH, #label + 2) end

local STATE_GROUPS = { opened = "ReviewState", merged = "ReviewReady", closed = "ReviewBlocker" }

---The header -- !iid • author • branches • state • approval • ready-to-merge
---• auto-merge -- as segments of { text, group } chunks. Approval and ready
---segments only when populated, and never the same thing twice.
local function header_segments(mr)
  local segments = {
    { { "!" .. tostring(mr.iid), "ReviewIid" } },
    { { "by " }, { "@" .. (mr.author_name or "?"), "ReviewAuthor" } },
    { { mr.source_branch or "?", "ReviewBranch" }, { " → " }, { mr.target_branch or "?", "ReviewBranch" } },
    { { mr.state or "?", STATE_GROUPS[mr.state] } },
  }
  local ap = mr.approval
  local approval = format_approval(ap)
  if approval then
    local count = #(ap.approved_by or {})
    -- The provider's verdict wins: N approvals can reach M without
    -- satisfying the rules. Without one the count decides.
    local ok = approval_verdict(ap)
    if ok == nil then ok = not (ap.required and ap.required > 0) or count >= ap.required end
    if count == 0 then ok = false end
    table.insert(segments, { { approval, ok and "ReviewApprovalOk" or "ReviewApprovalMissing" } })
  end
  local ready = format_ready(mr)
  if ready and ready ~= approval then
    table.insert(segments, { { ready, ready == "ready to merge" and "ReviewReady" or "ReviewBlocker" } })
  end
  if auto_merge_enabled(mr) then table.insert(segments, { { "auto-merge", "ReviewAutoMerge" } }) end
  return segments
end

---`segments` joined with "•" into rows of at most `width` cells, broken
---between segments only.
---@return string[] rows
---@return table[] spans  as wrap_tokens gives them
local function header_rows(segments, width)
  local cells = vim.fn.strdisplaywidth
  local SEP = "  •  "
  local rows, spans, cur = {}, {}, ""
  for _, segment in ipairs(segments) do
    local text = ""
    for _, chunk in ipairs(segment) do text = text .. chunk[1] end
    if cur ~= "" and cells(cur .. SEP .. text) > width then
      table.insert(rows, cur)
      cur = ""
    end
    if cur ~= "" then cur = cur .. SEP end
    for _, chunk in ipairs(segment) do
      if chunk[2] then table.insert(spans, { #rows + 1, #cur, #cur + #chunk[1], chunk[2] }) end
      cur = cur .. chunk[1]
    end
  end
  table.insert(rows, cur)
  return rows, spans
end

---`text` (markdown) with the lines longer than `width` cells broken between
---words. Blank lines and indentation stay; what continues a list item or a
---quote hangs under its text. Fenced code and table rows are left as they
---are, as is a word wider than the line (a URL). Exposed for tests.
---@param text string
---@param width integer
---@return string[]
function M._wrap_text(text, width)
  local cells = vim.fn.strdisplaywidth
  local out, fenced = {}, false
  for _, line in ipairs(vim.split(text or "", "\r?\n")) do
    local fence = line:match("^%s*```") or line:match("^%s*~~~")
    if fence then fenced = not fenced end
    if fence or fenced or cells(line) <= width or line:match("^%s*|") then
      table.insert(out, line)
    else
      local indent = line:match("^%s*")
      local body = line:sub(#indent + 1)
      local marker = body:match("^[-*+] ") or body:match("^%d+[.)] ") or ""
      local hang = indent .. (body:match("^> ") or string.rep(" ", cells(marker)))
      local cur, fresh = indent, true
      for word in body:gmatch("%S+") do
        if not fresh and cells(cur) + 1 + cells(word) > width then
          table.insert(out, cur)
          cur, fresh = hang, true
        end
        cur = cur .. (fresh and "" or " ") .. word
        fresh = false
      end
      table.insert(out, cur)
    end
  end
  return out
end

---What `tokens` say, without the wrapping: the lines of the `K` float.
---@return string[]
local function plain_lines(tokens)
  local out, cur = {}, {}
  for _, token in ipairs(tokens) do
    local text = type(token) == "table" and token[1] or token
    if text == "\n" then
      table.insert(out, table.concat(cur, " "))
      cur = {}
    else
      table.insert(cur, text)
    end
  end
  table.insert(out, table.concat(cur, " "))
  return out
end

local USER_PATTERNS = { { "@[%w_%-%.]+", "ReviewAuthor" }, { "%(none%)", "ReviewMuted" } }
local NONE_PATTERNS = { { "%(none%)", "ReviewMuted" } }

local function render_description()
  local p = panel_state()
  p.line_targets = {}
  local mr = state_mod.state.mr
  if not mr then
    set_lines({ "(no MR loaded)" })
    panel_hl.clear(p.buf)
    clear_buffer_keymaps()
    return
  end

  local width = panel_text_width()
  p.info_width = width
  local lines, marks = {}, {}
  local function emit(text, target)
    table.insert(lines, text)
    p.line_targets[#lines] = target
  end
  local function mark(line, from, to, group)
    table.insert(marks, { line - 1, from, to, group })
  end

  -- Header. Not a field: `e` does nothing on it.
  local rows, header_spans = header_rows(header_segments(mr), width)
  for _, text in ipairs(rows) do emit(text, { kind = "header" }) end
  for _, s in ipairs(header_spans) do mark(s[1], s[2], s[3], s[4]) end

  ---One field: its label, then `tokens` (see wrap_tokens) in the value
  ---column, over as many rows as they take.
  ---@param opts { patterns: table[]|nil, full: string[]|nil, ft: string|nil }|nil
  ---  patterns: { lua pattern, group } pairs coloured in the value;
  ---  full / ft: the lines and filetype of the `K` float (default: the value)
  local function field(section, label, tokens, opts)
    opts = opts or {}
    if #tokens == 0 then tokens = { { "(none)", "ReviewMuted" } } end
    local target = { kind = "field", section = section, full = opts.full or plain_lines(tokens), ft = opts.ft }
    local out, spans = wrap_tokens(pad(label, LABEL_WIDTH), tokens, width)
    local first = #lines + 1
    for _, text in ipairs(out) do emit(text, target) end
    mark(first, 0, #label, "ReviewSectionHeader")
    for _, s in ipairs(spans) do mark(first + s[1] - 1, s[2], s[3], s[4]) end
    for i, text in ipairs(out) do
      for _, pat in ipairs(opts.patterns or {}) do
        local from = LABEL_WIDTH + 1
        while true do
          local ms, me = text:find(pat[1], from)
          if not ms then break end
          mark(first + i - 1, ms - 1, me, pat[2])
          from = me + 1
        end
      end
    end
  end

  field("title", "Title", words(mr.title))

  -- The branch, then -- for an open MR -- how its head stands against it.
  local has_target = mr.target_branch and mr.target_branch ~= ""
  local target_tokens = { has_target and { mr.target_branch, "ReviewBranch" } or { "(unset)", "ReviewMuted" } }
  local lag = divergence_line(mr)
  if lag then
    table.insert(target_tokens, "")
    for _, word in ipairs(words(lag.text)) do table.insert(target_tokens, { word, lag.hl }) end
  end
  field("target_branch", "Target branch", target_tokens)

  -- CI/CD of the MR (review.ci): `e` opens the Pipeline panel.
  if ci.enabled() then
    local tokens = {}
    for i, l in ipairs(ci_info_lines()) do
      if i > 1 then table.insert(tokens, "\n") end
      if l.hl_end then
        -- "icon status" is coloured by the status, the counts are not.
        table.insert(tokens, { l.text:sub(1, l.hl_end), l.hl })
        vim.list_extend(tokens, words(l.text:sub(l.hl_end + 1)))
      else
        for _, word in ipairs(words(l.text)) do table.insert(tokens, { word, l.hl }) end
      end
    end
    field("pipeline", "Pipeline", tokens)
  end

  -- Read-only; skipped when the provider returned no approval state.
  if mr.approval then
    local tokens = {}
    for i, row in ipairs(approval_rows(mr.approval, width - LABEL_WIDTH)) do
      if i > 1 then table.insert(tokens, "\n") end
      vim.list_extend(tokens, row)
    end
    field("approvals", "Approvals", tokens, {
      patterns = USER_PATTERNS,
      full = approval_lines(mr.approval, 100),
    })
  end

  -- Issue of the source branch (tracker.nvim): `e` opens it.
  local issue_key, issue = tracker_issue(mr.source_branch)
  if issue_key then
    local tokens = { { issue_key, "ReviewIid" }, "" }
    if issue then
      table.insert(tokens, { "[" .. issue.status .. "]", "ReviewState" })
      table.insert(tokens, "")
      vim.list_extend(tokens, words(issue.summary))
    else
      table.insert(tokens, { "(loading…)", "ReviewMuted" })
    end
    field("tracker", "Issue", tokens)
  end

  field("draft", "Draft", { { mr.is_draft and "[x] yes" or "[ ] no", "ReviewDraft" } })
  field("assignees", "Assignees", user_tokens(mr.assignees), { patterns = USER_PATTERNS })
  field("reviewers", "Reviewers", user_tokens(mr.reviewers), { patterns = USER_PATTERNS })

  local labels = {}
  for i, label in ipairs(mr.labels or {}) do
    labels[i] = label .. (i < #mr.labels and "," or "")
  end
  field("labels", "Labels", labels)
  field("milestone", "Milestone", words(mr.milestone and mr.milestone.title))

  -- Time tracking is provider-dependent. GitLab returns a struct (possibly
  -- with zero values) → visible. GitHub has no time tracking API and returns
  -- nil → both fields skipped entirely.
  --
  -- Estimate and spent time are separate fields so that `e` can dispatch to
  -- two different editors: a plain duration prompt for the estimate, an
  -- add/set/reset menu for spent time.
  if mr.time_stats then
    local ts = mr.time_stats
    field("time_estimate", "Estimate", {
      ts.human_time_estimate
        or (ts.time_estimate and ts.time_estimate > 0 and format_seconds(ts.time_estimate))
        or "(none)",
    }, { patterns = NONE_PATTERNS })
    field("time_spent", "Spent time", {
      ts.human_total_time_spent
        or (ts.total_time_spent and ts.total_time_spent > 0 and format_seconds(ts.total_time_spent))
        or "(none)",
    }, { patterns = NONE_PATTERNS })
  end

  local participants = state_mod.state.participants or {}
  local everyone = {}
  for _, u in ipairs(participants) do table.insert(everyone, user_display(u)) end
  field("participants", "Participants", user_tokens(participants, true), {
    patterns = USER_PATTERNS,
    full = #everyone > 0 and everyone or nil,
  })

  -- Last, on the whole width: it is the one field with no length to speak
  -- of. Markdown, drawn like a note's body (|review.ui.markdown|): broken
  -- to the width and at its <br>s, the markup coloured and hidden. Only the
  -- rows are: `e` edits the description as it was written.
  local description = type(mr.description) == "string" and mr.description or ""
  local md_marks, md_first = {}, 0
  if description == "" then
    field("description", "Description", { { "(empty)", "ReviewMuted" } })
  else
    local target = {
      kind = "field", section = "description",
      full = markdown.breaks(description), ft = "markdown",
    }
    emit("", { kind = "gap", section = "description", full = target.full, ft = target.ft })
    emit("── Description ──", { kind = "section_header", section = "description", full = target.full, ft = target.ft })
    mark(#lines, 0, #lines[#lines], "ReviewSectionHeader")
    local body
    body, md_marks = markdown.layout(description, { width = width })
    md_first = #lines
    for _, text in ipairs(body) do emit(text, target) end
  end

  set_lines(lines)
  panel_hl.clear(p.buf)
  panel_hl.apply_marks(p.buf, marks)
  panel_hl.apply_markdown(p.buf, md_marks, md_first)
  clear_buffer_keymaps()

  local function edit()
    local t = current_target()
    if not t or not t.section then return end
    if t.section == "tracker" then
      local key = tracker_issue(mr.source_branch)
      local ok, tracker = pcall(require, "tracker")
      if key and ok then tracker.issue(key) end
      return
    end
    if t.section == "pipeline" then
      M.set_mode("pipeline")
      return
    end
    if M.hooks.on_section_edit then M.hooks.on_section_edit(t.section) end
  end
  map("e", edit)
  map("<CR>", edit)
  -- K: the field in full -- every name of a rule, the whole description --
  -- in a float as tall as the editor allows; K again steps into it.
  map("K", function()
    if commit_preview.enter() then return end
    local t = current_target()
    if t and t.full then commit_preview.open(t.full, p.win, t.ft or "") end
  end)
end

---Where the Info cursor is, in terms that survive a re-render: its field
---and the row within it, plus the window's top line. nil when the panel
---shows nothing yet.
---@return { row: integer, col: integer, topline: integer, section: string|nil, kind: string, offset: integer }|nil
local function info_anchor()
  local p = panel_state()
  if not p.win or not vim.api.nvim_win_is_valid(p.win) then return nil end
  local cursor = vim.api.nvim_win_get_cursor(p.win)
  local row, col = cursor[1], cursor[2]
  local targets = p.line_targets or {}
  local t = targets[row]
  if not t then return nil end
  local first = row
  while first > 1 and targets[first - 1] and targets[first - 1].kind == t.kind
    and targets[first - 1].section == t.section do
    first = first - 1
  end
  local info = vim.fn.getwininfo(p.win)[1]
  return {
    row = row, col = col, topline = info and info.topline or 1,
    section = t.section, kind = t.kind, offset = row - first,
  }
end

---Put the Info cursor back after a render. With `anchor` (a re-render: the
---pipeline was polled, the issue arrived, a field was edited) on the field
---it was on, the window scrolled as it was -- the rows above may have
---changed in number, and a cursor left on its row number would be on some
---other field. Without one (the mode was just switched to) on the first
---field, the panel scrolled to its top.
---
---Re-renders arrive from callbacks while the cursor is in some other window,
---hence the explicit window everywhere.
local function info_place_cursor(anchor)
  local p = panel_state()
  if not p.win or not vim.api.nvim_win_is_valid(p.win) then return end
  local targets = p.line_targets or {}
  local count = vim.api.nvim_buf_line_count(p.buf)
  local row, col, topline = 1, 0, 1
  if anchor then
    row, col, topline = anchor.row, anchor.col, anchor.topline
    for lnum = 1, count do
      local t = targets[lnum]
      if t and t.kind == anchor.kind and t.section == anchor.section then
        row = lnum
        -- The same row of the field, as far as it still has that many.
        for step = 1, anchor.offset do
          local nt = targets[lnum + step]
          if not (nt and nt.kind == t.kind and nt.section == t.section) then break end
          row = lnum + step
        end
        break
      end
    end
  else
    for lnum = 1, count do
      if targets[lnum] and targets[lnum].kind == "field" then row = lnum break end
    end
  end
  row = math.max(1, math.min(row, count))
  pcall(vim.api.nvim_win_call, p.win, function()
    vim.fn.winrestview({ lnum = row, col = col, topline = math.max(1, math.min(topline, count)) })
  end)
end

local function render_comments()
  local p = panel_state()
  p.line_targets = {}
  p.notes_sort = p.notes_sort or "status"
  local lines = {}
  -- The bodies are broken to the panel's width (it does not wrap) and their
  -- markdown is marked: |review.ui.markdown|.
  local width = panel_text_width()
  p.notes_width = width
  local md_marks = {}
  ---The rows of one note's body, each pointing at `target`.
  local function body_rows(text, first, rest, target)
    local rows, marks = markdown.layout(text, { width = width, first = first, rest = rest })
    for _, m in ipairs(marks) do
      m.row = m.row + #lines
      md_marks[#md_marks + 1] = m
    end
    for _, row in ipairs(rows) do
      table.insert(lines, row)
      p.line_targets[#lines] = target
    end
  end
  local raw_discussions = state_mod.state.discussions or {}
  local discussions = sort_discussions(raw_discussions, p.notes_sort)

  local visible = 0
  for _, d in ipairs(discussions) do
    if not (d.notes[1] and d.notes[1].system) then
      visible = visible + 1
      local first = d.notes[1]
      local pos = first and first.position
      local icon = highlights.icon_for(d)
      -- `pending` on a row = the note it shows is not submitted yet. A thread
      -- head can be published while one of its replies is pending, so the
      -- flag is per note, not per thread.
      local first_pending = first and first.pending == true
      local header
      if pos and pos ~= vim.NIL and (pos.new_path or pos.old_path) then
        header = string.format("%s %s:%s  @%s",
          icon,
          pos.new_path or pos.old_path,
          tostring(pos.new_line or pos.old_line or "?"),
          first.author or "?")
      elseif first and first.pending_kind == "summary" then
        header = string.format("%s (review summary)  @%s", icon, first.author or "?")
      else
        header = string.format("%s (global)  @%s", icon, (first and first.author) or "?")
      end
      if first_pending then header = header .. "  " .. panel_hl.PENDING_TAG end
      -- Written by an AI review (|review-ai|), and still yours to edit or drop.
      if first and ai.is_ai_note(first.id) then header = header .. "  " .. panel_hl.AI_TAG end
      table.insert(lines, header)
      p.line_targets[#lines] = {
        kind = "discussion_head",
        discussion_id = d.id,
        note_id = first and first.id,
        position = pos,
        pending = first_pending,
      }
      body_rows((first and first.body) or "", "    ", "    ", {
        kind = "discussion_body",
        discussion_id = d.id,
        note_id = first and first.id,
        position = pos,
        pending = first_pending,
      })
      for i = 2, #d.notes do
        local n = d.notes[i]
        if not n.system then
          local who = "@" .. (n.author or "?")
          if n.pending then who = who .. " " .. panel_hl.PENDING_TAG end
          if n.pending and ai.is_ai_note(n.id) then who = who .. " " .. panel_hl.AI_TAG end
          body_rows(n.body or "", string.format("    ↳ %s: ", who), "         ", {
            kind = "reply",
            discussion_id = d.id,
            note_id = n.id,
            position = pos,
            pending = n.pending == true,
          })
        end
      end
      table.insert(lines, "")
      p.line_targets[#lines] = nil
    end
  end

  if visible == 0 then
    table.insert(lines, "(no notes)")
  end
  set_lines(lines)
  panel_hl.clear(p.buf)
  panel_hl.apply_notes(p.buf, lines, p.line_targets)
  panel_hl.apply_markdown(p.buf, md_marks, 0)

  clear_buffer_keymaps()
  map("<CR>", function()
    local t = current_target()
    if t and M.hooks.on_comment_jump then M.hooks.on_comment_jump(t) end
  end)
  map("d", function()
    local t = current_target()
    if t and M.hooks.on_comment_delete then M.hooks.on_comment_delete(t) end
  end)
  map("e", function()
    local t = current_target()
    if t and M.hooks.on_comment_edit then M.hooks.on_comment_edit(t) end
  end)
  map("c", function()
    if M.hooks.on_global_comment then M.hooks.on_global_comment() end
  end)
  map("a", function()
    local t = current_target()
    if t and M.hooks.on_comment_reply then M.hooks.on_comment_reply(t) end
  end)
  map("r", function()
    local t = current_target()
    if t and M.hooks.on_comment_resolve_toggle then M.hooks.on_comment_resolve_toggle(t) end
  end)
  map("R", function()
    if M.hooks.on_comment_resolve_all then M.hooks.on_comment_resolve_all() end
  end)
  map("s", function()
    p.notes_sort = next_sort(p.notes_sort or "status")
    M.refresh()
  end)
  -- Pending review (review.review_mode). Capitals: none of them is something
  -- to hit by accident next to d / e / s.
  map("P", function()
    if M.hooks.on_review_start then M.hooks.on_review_start() end
  end)
  map("S", function()
    if M.hooks.on_review_submit then M.hooks.on_review_submit() end
  end)
  map("X", function()
    if M.hooks.on_review_discard then M.hooks.on_review_discard() end
  end)
end

-- ---------------------------------------------------------------- AI panel
--
-- The private summary of the MR's AI review (|review-ai|): one line saying
-- who wrote it, for which head and what became of its remarks, then the
-- summary itself, wrapped to the panel. It is read here and nowhere else --
-- nothing of it is ever sent to the forge.

local PHASES = {
  checking = "checking the MR",
  threads = "reading the notes",
  diffing = "reading the diff",
  reading = "the model is working",
  saving = "saving the notes",
}

---12345 -> "12.3k"
local function short_count(n)
  if n >= 1000000 then return string.format("%.1fM", n / 1000000) end
  if n >= 10000 then return string.format("%.0fk", n / 1000) end
  if n >= 1000 then return string.format("%.1fk", n / 1000) end
  return tostring(n)
end

---The last `count` rows of `text` broken to `width`.
local function tail_rows(text, width, count)
  local rows = M._wrap_text(vim.trim(text), width)
  local out = {}
  for i = math.max(1, #rows - count + 1), #rows do out[#out + 1] = rows[i] end
  return out
end

---One row of a remark: where it goes, then as much of it as fits.
local function remark_row(prefix, body, width)
  local text = prefix .. (body or ""):gsub("%s+", " ")
  if vim.fn.strdisplaywidth(text) > width then
    text = vim.fn.strcharpart(text, 0, math.max(1, width - 1)) .. "…"
  end
  return text
end

---What a running AI review is doing: its log, the tokens so far, and the
---answer as far as the model has written it.
---@param add fun(text: string, group: string|nil)
---@param running table  ReviewAiState.running
---@param width integer
local function render_ai_live(add, running, width)
  local live = running.live
  if type(live) ~= "table" then return end

  local tokens, parts = live.tokens or {}, {}
  if tokens.input then parts[#parts + 1] = short_count(tokens.input) .. " in" end
  if tokens.output then parts[#parts + 1] = short_count(tokens.output) .. " out" end
  if tokens.thinking then
    parts[#parts + 1] = short_count(tokens.thinking) .. " of them thinking"
  elseif tokens.thinking_estimate then
    parts[#parts + 1] = "thinking ~" .. short_count(tokens.thinking_estimate)
  end
  local elapsed = os.time() - (running.started or os.time())
  add(string.format("tokens: %s  ·  %d:%02d", #parts > 0 and table.concat(parts, " · ") or "none yet",
    math.floor(elapsed / 60), elapsed % 60), "ReviewMuted")
  add("")
  for _, entry in ipairs(live.log or {}) do
    add(os.date("%H:%M:%S", entry.at) .. "  " .. entry.text)
  end

  local digest = live.answer ~= "" and require("review.ai.live").digest(live.answer) or nil
  if digest then
    add("")
    add(string.format("answer so far: %d comment%s · %d repl%s · %d question%s · summary %s chars",
      #digest.comments, #digest.comments == 1 and "" or "s",
      #digest.replies, #digest.replies == 1 and "y" or "ies",
      #digest.questions, #digest.questions == 1 and "" or "s",
      short_count(digest.summary_chars)), "ReviewSectionHeader")
    for _, c in ipairs(digest.comments) do
      add(remark_row(string.format("  %s:%s%s  ", c.path ~= "" and c.path or "?", tostring(c.line or "?"),
        c.suggestion and " [suggestion]" or ""), c.body, width))
    end
    for _, r in ipairs(digest.replies) do
      add(remark_row(string.format("  ↳ %s  ", r.thread ~= "" and r.thread or "?"), r.body, width))
    end
    for _, q in ipairs(digest.questions) do
      add(remark_row("  ? ", q, width))
    end
    if digest.writing ~= "" then
      add("")
      add("writing:", "ReviewMuted")
      for _, row in ipairs(tail_rows(digest.writing, width - 2, 4)) do add("  " .. row) end
    end
  elseif (live.text or "") ~= "" then
    add("")
    for _, row in ipairs(tail_rows(live.text, width - 2, 4)) do add("  " .. row) end
  end
end

---"claude · opus" of a run or of a stored summary.
local function ai_who(provider, model)
  if model and model ~= "" and model ~= "default" then
    return tostring(provider or "?") .. " · " .. tostring(model)
  end
  return tostring(provider or "?")
end

local function ai_hints()
  local st = ai.get()
  local out = {}
  if st and st.running then
    table.insert(out, { "X", "cancel" })
  else
    table.insert(out, { "r", (st and st.doc) and "run again" or "run AI review" })
    table.insert(out, { "R", "choose files" })
  end
  table.insert(out, { "h/[", "prev mode" })
  table.insert(out, { "l/]", "next mode" })
  table.insert(out, { "q", "end review" })
  return out
end

local function render_ai()
  local p = panel_state()
  p.line_targets = {}
  local lines, marks = {}, {}
  local function add(text, group)
    table.insert(lines, text)
    if group then table.insert(marks, { #lines - 1, 0, #text, group }) end
  end

  local st = ai.get() or {}
  local mr = state_mod.state.mr or {}
  local width = panel_text_width()
  p.ai_width = width
  -- The summary's headings: coloured here only where markdown is not.
  local headings = {}

  if st.running then
    add(string.format("(AI review running: %s - %s, since %s)",
      ai_who(st.running.provider, st.running.model),
      PHASES[st.running.phase] or st.running.phase,
      os.date("%H:%M", st.running.started)), "ReviewAiRunning")
    render_ai_live(add, st.running, width)
  elseif st.err then
    add("(last run failed: " .. st.err:gsub("%s+", " ") .. ")", "ReviewBlocker")
  end

  -- While a review runs the panel shows what the model is doing; the
  -- summary -- the new one -- appears when it is done.
  local doc = st.doc
  if st.running then
    -- nothing more
  elseif not doc then
    if #lines > 0 then add("") end
    add("(no AI review of this MR yet - r runs one, R chooses its files first)", "ReviewMuted")
  else
    if #lines > 0 then add("") end
    local meta = doc.meta
    local facts = {
      ai_who(meta.ai_provider, meta.model),
      meta.created or "?",
      "head " .. tostring(meta.head_sha or "?"):sub(1, 8),
      string.format("%s pending notes saved", meta.notes_created or "0"),
    }
    if tonumber(meta.suggestions) and tonumber(meta.suggestions) > 0 then
      table.insert(facts, meta.suggestions .. " with a suggestion")
    end
    if tonumber(meta.replies_created) and tonumber(meta.replies_created) > 0 then
      table.insert(facts, meta.replies_created .. " replies")
    end
    if tonumber(meta.threads_read) then
      table.insert(facts, meta.threads_read .. " threads read")
    end
    if tonumber(meta.tokens_in) and tonumber(meta.tokens_out) then
      local cached = tonumber(meta.tokens_cached)
      table.insert(facts, string.format("%s in%s / %s out tokens",
        short_count(tonumber(meta.tokens_in)),
        (cached and cached > 0) and string.format(" (%s cached)", short_count(cached)) or "",
        short_count(tonumber(meta.tokens_out))))
    end
    if tonumber(meta.cost_usd) then
      table.insert(facts, string.format("$%s at list price", meta.cost_usd))
    end
    if tonumber(meta.prompt_bytes) then
      table.insert(facts, string.format("%.0f kB sent", tonumber(meta.prompt_bytes) / 1024))
    end
    if tonumber(meta.notes_failed) and tonumber(meta.notes_failed) > 0 then
      table.insert(facts, meta.notes_failed .. " not saved")
    end
    if tonumber(meta.not_anchored) and tonumber(meta.not_anchored) > 0 then
      table.insert(facts, meta.not_anchored .. " without a line")
    end
    -- As many facts to a row as the panel is wide (it does not wrap).
    local row = ""
    for _, fact in ipairs(facts) do
      local longer = row == "" and fact or (row .. "  ·  " .. fact)
      if row ~= "" and vim.fn.strdisplaywidth(longer) > width then
        add(row, "ReviewMuted")
        row = fact
      else
        row = longer
      end
    end
    add(row, "ReviewMuted")
    if mr.head_sha and meta.head_sha and mr.head_sha ~= meta.head_sha then
      add(string.format("⚠ written for %s - the MR is now at %s",
        meta.head_sha:sub(1, 8), mr.head_sha:sub(1, 8)), "ReviewBlocker")
    end
    add("private: stays on this machine, never sent to the forge", "ReviewMuted")
    add("")
    for _, line in ipairs(M._wrap_text(doc.body or "", width)) do
      add(line)
      if line:match("^#+ ") then table.insert(headings, { #lines - 1, 0, #line, "ReviewSectionHeader" }) end
    end
  end

  -- A running review is followed like a log: the newest row stays in view,
  -- unless the reader has moved up in the panel to read. When it ends, the
  -- summary is shown from its top.
  local win_ok = p.win and vim.api.nvim_win_is_valid(p.win)
  local follow = false
  if st.running and win_ok then
    local at = vim.api.nvim_win_get_cursor(p.win)[1]
    follow = not p.ai_live or vim.api.nvim_get_current_win() ~= p.win
        or at >= vim.api.nvim_buf_line_count(p.buf)
  end
  local ended = p.ai_live and not st.running
  p.ai_live = st.running ~= nil or nil

  local changed = set_lines(lines)
  panel_hl.clear(p.buf)
  panel_hl.apply_marks(p.buf, marks)
  if p.buf_kind == "doc" then
    if vim.api.nvim_get_option_value("filetype", { buf = p.buf }) ~= FT_DOC then
      -- Now that the text is there: whatever draws markdown for this
      -- filetype finds a whole document.
      vim.api.nvim_set_option_value("filetype", FT_DOC, { buf = p.buf })
      p.doc_markdown = pcall(vim.treesitter.start, p.buf, "markdown")
    elseif changed then
      -- Text set through the API reaches a renderer late, or not at all
      -- while the cursor is in another window.
      pcall(vim.api.nvim_exec_autocmds, "TextChanged", { buffer = p.buf, modeline = false })
    end
  end
  if not (p.buf_kind == "doc" and p.doc_markdown) then panel_hl.apply_marks(p.buf, headings) end
  if win_ok and (follow or ended) then
    pcall(vim.api.nvim_win_set_cursor, p.win, { follow and #lines or 1, 0 })
  end

  clear_buffer_keymaps()
  map("r", function()
    if M.hooks.on_ai_run then M.hooks.on_ai_run() end
  end)
  map("R", function()
    if M.hooks.on_ai_select then M.hooks.on_ai_select() end
  end)
  map("X", function()
    if M.hooks.on_ai_cancel then M.hooks.on_ai_cancel() end
  end)
end

local RENDERERS = {
  commits = render_commits,
  info = render_description,
  notes = render_comments,
  pipeline = render_pipeline,
  ai = render_ai,
}

-- ---------------------------------------------------------------- public API

---Hints of the Notes mode, with the pending-review keys that apply right now:
---`P` to start one, or `S` / `X` to end the one in progress.
local function notes_hints()
  local review = state_mod.state.review
  local extra
  if review and review.supported == false then
    extra = {}
  elseif review and review.active then
    extra = { { "S", "submit review" }, { "X", "discard review" } }
  else
    extra = { { "P", "start review" } }
  end
  local out = {}
  for _, e in ipairs(HINTS.notes) do
    -- Keep the mode-switch / quit hints last, as in the other modes.
    if e[1] == "h/[" then
      for _, x in ipairs(extra) do table.insert(out, x) end
    end
    table.insert(out, e)
  end
  return out
end

---"REVIEW · N pending" (winbar markup) while a review is in progress, nil
---otherwise. Shown in every mode: what `c` / `s` / `a` do depends on it,
---wherever the user happens to look.
local function review_badge()
  local review = state_mod.state.review
  if not (review and review.active) then return nil end
  return string.format("%%#ReviewPending#REVIEW · %d pending%%*", review.count or 0)
end

---"AI review running" (winbar markup) while one is, nil otherwise. Shown in
---every mode: it takes minutes, and its notes arrive wherever the user is.
local function ai_badge()
  local st = ai.get()
  if not (st and st.running) then return nil end
  return "%#ReviewAiRunning#AI review running%*"
end

local function build_winbar(mode)
  local title = TITLE[mode] or "Panel"
  local hint_list = HINTS[mode]
  if mode == "notes" then
    hint_list = notes_hints()
  elseif mode == "pipeline" then
    hint_list = pipeline_hints()
    title = title .. " (" .. ci.capabilities().name .. ")"
  elseif mode == "ai" then
    hint_list = ai_hints()
  end
  local hints = format_hints(hint_list)
  local badge = review_badge()
  if badge then title = title .. "  " .. badge end
  local running = ai_badge()
  if running then title = title .. "  " .. running end
  if mode == "notes" then
    local unresolved, total = discussion_util.counts(state_mod.state.discussions)
    local status_icon
    if total == 0 then
      status_icon = highlights.ICON_COMMENT
    elseif unresolved > 0 then
      status_icon = highlights.ICON_UNRESOLVED
    else
      status_icon = highlights.ICON_RESOLVED
    end
    local sort_mode = (panel_state().notes_sort) or "status"
    return string.format("  %s  %d/%d %s  │  sort: %s  │  %s",
      title, unresolved, total, status_icon, sort_mode, hints)
  end
  return string.format("  %s  │  %s", title, hints)
end

---Foldexpr called by Neovim. Returns the fold level for `lnum` (1-indexed)
---based on `line_targets[lnum].kind`. Discussion heads start a new fold at
---level 1; bodies and replies stay at level 1; everything else (separators,
---empty lines) is level 0.
---
---A window opened while the panel is current (a `vim.ui.select` picker, a
---prompt, any float) inherits the panel's fold options, this expression
---included, and would fold its own lines by the panel's rows. Neovim
---evaluates a foldexpr with the folded window's buffer as the current one,
---so anything that is not the panel buffer gets no folds at all.
function M.fold_expr(lnum)
  -- Such a window can also outlive the session or sit in another tab, where
  -- there is no session state to index.
  local session = state_mod.state
  local p = session and session.panel
  if not p or vim.api.nvim_get_current_buf() ~= p.buf then return "0" end
  local target = p.line_targets and p.line_targets[lnum]
  if not target then return "0" end
  if target.kind == "discussion_head" then return ">1" end
  if target.kind == "discussion_body" or target.kind == "reply" then return "1" end
  return "0"
end

local function setup_notes_folds()
  local p = panel_state()
  if not p.buf or not vim.api.nvim_buf_is_valid(p.buf) then return end
  if not p.win or not vim.api.nvim_win_is_valid(p.win) then return end
  -- foldmethod / foldexpr / foldenable / foldlevel / foldcolumn are all
  -- WINDOW-local options (not buffer-local). Pass `win = ...` not `buf =`.
  pcall(vim.api.nvim_set_option_value, "foldmethod", "expr", { win = p.win })
  pcall(vim.api.nvim_set_option_value, "foldexpr",
    "v:lua.require'review.ui.bottom_panel'.fold_expr(v:lnum)",
    { win = p.win })
  pcall(vim.api.nvim_set_option_value, "foldenable", true, { win = p.win })
  pcall(vim.api.nvim_set_option_value, "foldlevel", 0, { win = p.win })
  pcall(vim.api.nvim_set_option_value, "foldcolumn", "0", { win = p.win })
  -- Recompute folds from scratch (the buffer was just rewritten).
  pcall(vim.api.nvim_win_call, p.win, function() vim.cmd("silent! normal! zx") end)
end

local function clear_folds()
  local p = panel_state()
  if not p.win or not vim.api.nvim_win_is_valid(p.win) then return end
  pcall(vim.api.nvim_set_option_value, "foldmethod", "manual", { win = p.win })
  pcall(vim.api.nvim_set_option_value, "foldexpr", "0", { win = p.win })
  pcall(vim.api.nvim_win_call, p.win, function() vim.cmd("silent! normal! zE") end)
end

function M.set_mode(mode)
  if not RENDERERS[mode] then return end
  if mode == "pipeline" and not ci.enabled() then return end
  if mode == "ai" and not ai.enabled() then return end
  local p = panel_state()
  local switched = p.mode ~= mode
  -- A commit float belongs to the rows it was opened from: a re-render or a
  -- mode switch leaves it pointing at nothing. Info keeps its float through
  -- a re-render: its cursor stays on the field (below), and a pipeline that
  -- is polled would otherwise shut the description being read.
  if switched or mode ~= "info" then commit_preview.close() end
  p.mode = mode
  if not p.buf or not vim.api.nvim_buf_is_valid(p.buf) then return end
  local anchor = (mode == "info" and not switched) and info_anchor() or nil
  -- A finished AI review's summary is a document; everything else is rows.
  local st = mode == "ai" and ai.get() or nil
  local doc = st ~= nil and st.running == nil and st.doc ~= nil
  use_buf(doc and "doc" or "rows")
  RENDERERS[mode]()
  -- Markdown with its markup hidden: the summary, a note's body, the
  -- description.
  set_win_options(doc or mode == "notes" or mode == "info")
  if p.win and vim.api.nvim_win_is_valid(p.win) then
    pcall(vim.api.nvim_set_option_value, "winbar", build_winbar(mode), { win = p.win })
  end
  if mode == "notes" then
    setup_notes_folds()
  else
    clear_folds()
  end
  -- After the folds of Notes are gone: a row inside one is not a place for
  -- the cursor.
  if mode == "info" then info_place_cursor(anchor) end
  -- Coming back to the pipeline after a while: show where it is now. Only on
  -- a switch -- a re-render must never start a fetch (the fetch re-renders).
  if switched and (mode == "info" or mode == "pipeline") then
    ci.ensure_fresh(vim.api.nvim_get_current_tabpage())
  end
end

---Only the winbar of the mode on screen (it carries the "AI review running"
---marker and the hints), without drawing the rows again.
function M.refresh_winbar()
  local p = panel_state()
  if p and p.mode and p.win and vim.api.nvim_win_is_valid(p.win) then
    pcall(vim.api.nvim_set_option_value, "winbar", build_winbar(p.mode), { win = p.win })
  end
end

---Move the panel cursor to the head line of the discussion with `discussion_id`,
---then collapse all other folds and expand only this one (`zM` then `zv`).
---No-op if panel is closed, mode is not "notes", or the discussion isn't
---rendered in the current line_targets (e.g. system note, filtered out).
---@param discussion_id any
function M.scroll_to_discussion(discussion_id)
  local p = panel_state()
  if p.mode ~= "notes" then return end
  if not p.win or not vim.api.nvim_win_is_valid(p.win) then return end
  if not discussion_id then return end
  for line, target in pairs(p.line_targets or {}) do
    if target and target.kind == "discussion_head" and target.discussion_id == discussion_id then
      pcall(vim.api.nvim_win_set_cursor, p.win, { line, 0 })
      pcall(vim.api.nvim_win_call, p.win, function()
        vim.cmd("silent! normal! zMzv")
      end)
      return
    end
  end
end

---Collapse every fold in the notes panel. Used by the cursor-driven
---auto-expand path when the diffview cursor isn't on any commented line —
---the panel returns to its default "all collapsed" state.
function M.collapse_all()
  local p = panel_state()
  if p.mode ~= "notes" then return end
  if not p.win or not vim.api.nvim_win_is_valid(p.win) then return end
  pcall(vim.api.nvim_win_call, p.win, function()
    vim.cmd("silent! normal! zM")
  end)
end

function M.refresh()
  local p = panel_state()
  if not p.buf or not vim.api.nvim_buf_is_valid(p.buf) then return end
  p.stale = nil
  M.set_mode(p.mode or "commits")
end

---Public mode order used by the `[` / `]` keymaps. Pipeline sits next to
---Info (both describe the MR) and only exists with `ci.enabled`; AI comes
---last, after the notes its review writes, and only with `ai.enabled`.
---@return string[]
local function mode_cycle()
  local cycle = ci.enabled() and { "info", "pipeline", "commits", "notes" }
      or { "info", "commits", "notes" }
  if ai.enabled() then table.insert(cycle, "ai") end
  return cycle
end

---Switches to the mode `step` slots away from the current one (1 = next,
----1 = previous). Wraps around at both ends.
---@param step integer
function M.cycle_mode(step)
  local p = panel_state()
  local current = p.mode or "info"
  local cycle = mode_cycle()
  local idx
  for i, m in ipairs(cycle) do
    if m == current then idx = i; break end
  end
  if not idx then idx = 1 end
  local n = #cycle
  -- Lua's modulo on negative offsets needs the +n nudge to land in [1, n].
  local next_idx = ((idx - 1 + step) % n + n) % n + 1
  M.set_mode(cycle[next_idx])
end

function M.open(initial_mode)
  local cfg = config_mod.get()
  local height = (cfg.panel and cfg.panel.height) or 12
  local p = panel_state()

  -- Define / link highlight groups once per Nvim session. Idempotent inside.
  panel_hl.setup_groups()

  vim.cmd(string.format("botright %dsplit", height))
  p.win = vim.api.nvim_get_current_win()

  -- What the modes without markdown put back (set_win_options).
  p.win_base = {
    conceallevel = vim.api.nvim_get_option_value("conceallevel", { win = p.win }),
    concealcursor = vim.api.nvim_get_option_value("concealcursor", { win = p.win }),
  }
  p.buf, p.buf_kind = nil, nil
  use_buf("rows")
  set_win_options(false)

  initial_mode = initial_mode or "commits"
  -- A mode that is switched off (Pipeline without `ci.enabled`) would leave
  -- the new panel blank.
  if initial_mode == "pipeline" and not ci.enabled() then initial_mode = "info" end
  if initial_mode == "ai" and not ai.enabled() then initial_mode = "info" end
  -- Rows of a panel that was closed say nothing about this empty buffer.
  p.line_targets = {}
  M.set_mode(initial_mode)
end

-- The Info rows are broken to the panel's width when they are drawn: a
-- panel that changed width is drawn again (TabEnter: the terminal may have
-- been resized while the session's tab was not the current one). So is a
-- panel whose data changed while its tab was away (`stale`, set by the
-- controller instead of drawing into another tab's panel).
pcall(vim.api.nvim_create_autocmd, { "WinResized", "VimResized", "TabEnter" }, {
  group = vim.api.nvim_create_augroup("ReviewPanelResize", { clear = true }),
  callback = function()
    vim.schedule(function()
      local p = panel_state()
      if not p or not p.buf or not vim.api.nvim_buf_is_valid(p.buf) then return end
      if not p.win or not vim.api.nvim_win_is_valid(p.win) then return end
      if p.stale then
        p.stale = nil
        return M.refresh()
      end
      -- Info, Notes and AI are the modes that break their text to the width.
      if p.mode == "info" then
        if p.info_width ~= panel_text_width() then M.refresh() end
      elseif p.mode == "ai" then
        if p.ai_width ~= panel_text_width() then M.refresh() end
      elseif p.mode == "notes" then
        if p.notes_width ~= panel_text_width() then M.refresh() end
      end
    end)
  end,
})

function M.close()
  local p = panel_state()
  if p.win and vim.api.nvim_win_is_valid(p.win) then
    pcall(vim.api.nvim_win_close, p.win, true)
  end
  p.win = nil
  p.buf = nil
end

function M.is_open()
  local p = panel_state()
  return p.win ~= nil and vim.api.nvim_win_is_valid(p.win)
end

return M
