-- Highlight rendering for the bottom panel.
--
-- We use buffer extmarks (`nvim_buf_set_extmark`) bound to a dedicated
-- namespace per buffer. Highlights are reapplied after every render
-- because re-render rewrites the buffer contents from scratch.
--
-- Group names are linked to standard semantic groups with `default = true`
-- so user colorschemes / overrides win.

local M = {}

local NS_NAME = "review_panel_hl"

---@type table<string, string>  group -> link target
local GROUPS = {
  ReviewIid             = "Number",
  ReviewAuthor          = "Identifier",
  ReviewBranch          = "Type",
  ReviewSha             = "Number",
  ReviewState           = "Constant",
  ReviewSectionHeader   = "Title",
  ReviewApprovalOk      = "DiagnosticOk",
  ReviewApprovalMissing = "DiagnosticWarn",
  ReviewReady           = "DiagnosticOk",
  ReviewBlocker         = "DiagnosticWarn",
  ReviewDraft           = "Special",
  ReviewAutoMerge       = "DiagnosticInfo",
  ReviewIconComment     = "DiagnosticInfo",
  ReviewIconUnresolved  = "DiagnosticError",
  ReviewIconResolved    = "DiagnosticOk",
  -- A note of a review that is not submitted yet, and its "(pending)" tag.
  ReviewIconPending     = "DiagnosticWarn",
  ReviewPending         = "DiagnosticWarn",
  ReviewPath            = "Directory",
  ReviewLine            = "Number",
  ReviewSystemNote      = "Comment",
  ReviewMuted           = "Comment",
  -- Pipeline status (Info "Pipeline" field, Pipeline panel; |review-ci|).
  ReviewCiSuccess       = "DiagnosticOk",
  ReviewCiFailed        = "DiagnosticError",
  ReviewCiRunning       = "DiagnosticWarn",
  ReviewCiManual        = "DiagnosticInfo",
  ReviewCiMuted         = "Comment",
  -- AI review (|review-ai|): the "running" marker, and the "(ai)" tag on a
  -- pending note one wrote.
  ReviewAiRunning       = "DiagnosticInfo",
  ReviewAiTag           = "DiagnosticInfo",
  -- Markdown in a note's body (Notes panel) and in the description (Info
  -- panel): linked to what treesitter gives the same markup in a markdown
  -- file.
  ReviewMdCode          = "@markup.raw",
  ReviewMdCodeBlock     = "@markup.raw.block",
  ReviewMdStrong        = "@markup.strong",
  ReviewMdEmph          = "@markup.italic",
  ReviewMdStrike        = "@markup.strikethrough",
  ReviewMdLink          = "@markup.link.label",
  ReviewMdUrl           = "@markup.link.url",
  ReviewMdHeading       = "@markup.heading",
  ReviewMdList          = "@markup.list",
  ReviewMdQuote         = "@markup.quote",
  -- Note-preview float (|review-note-preview|).
  ReviewPreviewNormal   = "NormalFloat",
  ReviewPreviewBorder   = "FloatBorder",
  ReviewSuggestionAdd   = "DiffAdd",
  ReviewSuggestionDel   = "DiffDelete",
  ReviewSuggestionLabel = "Comment",
  ReviewReplyMarker     = "Special",
  ReviewSeparator       = "Comment",
  ReviewDate            = "Comment",
  -- Commits panel (|review-panel-commits|). Linked to diffview's own groups:
  -- the rows are laid out like its file history, so they should read alike.
  ReviewCommitAll       = "DiffviewFilePanelTitle",
  ReviewCommitFiles     = "DiffviewFilePanelCounter",
  ReviewCommitAdd       = "DiffviewFilePanelInsertions",
  ReviewCommitDel       = "DiffviewFilePanelDeletions",
  ReviewCommitSep       = "DiffviewNonText",
  ReviewCommitRef       = "DiffviewReference",
  ReviewCommitSubject   = "DiffviewFilePanelFileName",
  ReviewCommitMeta      = "DiffviewFilePanelPath",
}

local groups_set_up = false

---Idempotent. Define / link highlight groups. Called from bottom_panel.open.
function M.setup_groups()
  if groups_set_up then return end
  groups_set_up = true
  for group, link in pairs(GROUPS) do
    pcall(vim.api.nvim_set_hl, 0, group, { link = link, default = true })
  end
end

---Get (or create) the namespace for this buffer's panel.
---@param buf integer
---@return integer
function M.ns()
  return vim.api.nvim_create_namespace(NS_NAME)
end

---Clear all extmarks owned by this module from the buffer.
---@param buf integer
function M.clear(buf)
  if buf and vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_clear_namespace, buf, M.ns(), 0, -1)
  end
end

---Add a highlight extmark for `[start_col, end_col)` on `row` (0-indexed).
---@param buf integer
---@param row integer  0-indexed
---@param start_col integer  byte column, 0-indexed
---@param end_col integer  exclusive
---@param hl_group string
local function hl(buf, row, start_col, end_col, hl_group)
  if start_col >= end_col or start_col < 0 then return end
  pcall(vim.api.nvim_buf_set_extmark, buf, M.ns(), row, start_col, {
    end_col = end_col,
    hl_group = hl_group,
  })
end

---Highlights a whole row INCLUDING the cells past end-of-line. `hl` stops at
---the last character, which leaves a diff row's background ending mid-float.
---@param buf integer
---@param row integer  0-indexed
---@param hl_group string
local function hl_line(buf, row, hl_group)
  pcall(vim.api.nvim_buf_set_extmark, buf, M.ns(), row, 0, {
    end_row = row + 1,
    hl_group = hl_group,
    hl_eol = true,
  })
end

---Searches `line` for `pattern` (Lua pattern) and applies `hl_group` to all
---matches. Useful for one-off region highlighting after rendering.
---@param buf integer
---@param row integer
---@param line string
---@param pattern string  Lua pattern with optional captures; whole match used
---@param hl_group string
local function hl_pattern(buf, row, line, pattern, hl_group)
  local s, e = 1, nil
  while true do
    local ms, me = line:find(pattern, s)
    if not ms then break end
    hl(buf, row, ms - 1, me, hl_group)
    s = me + 1
    e = me
    if e == nil then break end
  end
end

-- --------------------------------------------------------------- Commits

---Highlights one commit line: `<short_sha>  <author> — <subject>`.
local function highlight_commit_line(buf, row, line)
  -- Short SHA at the start: 7-12 hex digits.
  local s, e = line:find("^[%da-f]+")
  if s then hl(buf, row, s - 1, e, "ReviewSha") end
  -- Author: between two spaces and " — " (em-dash) / " - "
  hl_pattern(buf, row, line, "@?[%w_%-%.]+%s+[—–-]", "ReviewAuthor")
end

---@param buf integer
---@param lines string[]
---@param line_targets table<integer, table>
function M.apply_commits(buf, lines, line_targets)
  for i, line in ipairs(lines) do
    local target = line_targets[i]
    if target and target.kind == "commit" then
      highlight_commit_line(buf, i - 1, line)
    end
  end
end

---Applies pre-computed highlight spans. For renderers that know their
---columns while building a line (the Info and Commits panels) — cheaper and
---exact, where re-finding the fields with patterns would trip over subjects
---that look like them.
---@param buf integer
---@param marks { [1]: integer, [2]: integer, [3]: integer, [4]: string }[]
---  { row (0-indexed), start_col, end_col (exclusive), hl_group }
function M.apply_marks(buf, marks)
  for _, m in ipairs(marks) do
    hl(buf, m[1], m[2], m[3], m[4])
  end
end

---Applies the marks of |review.ui.markdown|.layout: highlights, and the
---markup's own characters hidden (they show where the window does not
---conceal).
---@param buf integer
---@param marks ReviewMdMark[]
---@param offset integer  0-based row of the marks' row 0
function M.apply_markdown(buf, marks, offset)
  for _, m in ipairs(marks) do
    if m.conceal then
      if m.e > m.s then
        pcall(vim.api.nvim_buf_set_extmark, buf, M.ns(), offset + m.row, m.s, {
          end_col = m.e,
          conceal = "",
        })
      end
    elseif m.group then
      hl(buf, offset + m.row, m.s, m.e, m.group)
    end
  end
end

-- ----------------------------------------------------------------- Notes

local ICON_HL = {
  ["💬"] = "ReviewIconComment",
  ["❌"] = "ReviewIconUnresolved",
  ["✅"] = "ReviewIconResolved",
  ["📝"] = "ReviewIconPending",
}

-- Tag the panel and the preview float put on a not-yet-submitted note.
M.PENDING_TAG = "(pending)"

local function highlight_pending_tag(buf, row, line)
  local s = line:find(M.PENDING_TAG, 1, true)
  if s then hl(buf, row, s - 1, s - 1 + #M.PENDING_TAG, "ReviewPending") end
end

-- Tag the Notes panel puts on a pending note an AI review wrote. It ends
-- the header row, so only a match at the end counts.
M.AI_TAG = "(ai)"

local function highlight_thread_head(buf, row, line)
  highlight_pending_tag(buf, row, line)
  if line:sub(-#M.AI_TAG) == M.AI_TAG then
    hl(buf, row, #line - #M.AI_TAG, #line, "ReviewAiTag")
  end
  -- Icon at start (one of 💬❌✅📝, multibyte). Find by exact prefix match.
  for icon, group in pairs(ICON_HL) do
    if line:sub(1, #icon) == icon then
      hl(buf, row, 0, #icon, group)
      break
    end
  end

  -- File path : line  e.g. "src/foo.lua:42"
  local s, e, path, ln = line:find("([%w%./_%-]+):(%d+)")
  if s and path and ln then
    hl(buf, row, s - 1, s - 1 + #path, "ReviewPath")
    hl(buf, row, e - #ln, e, "ReviewLine")
  end

  -- (global) marker
  local gs = line:find("%(global%)")
  if gs then hl(buf, row, gs - 1, gs - 1 + #"(global)", "ReviewMuted") end

  -- @author
  hl_pattern(buf, row, line, "@[%w_%-%.]+", "ReviewAuthor")
end

---@param buf integer
---@param lines string[]
---@param line_targets table<integer, table>
function M.apply_notes(buf, lines, line_targets)
  for i, line in ipairs(lines) do
    local row = i - 1
    local target = line_targets[i]
    if target and target.kind == "discussion_head" then
      highlight_thread_head(buf, row, line)
    elseif target and (target.kind == "discussion_body" or target.kind == "reply") then
      hl_pattern(buf, row, line, "@[%w_%-%.]+", "ReviewAuthor")
      -- Only the reply's own header row carries the tag; a body that happens
      -- to contain the word must not light up.
      if target.pending and line:find("↳", 1, true) then
        highlight_pending_tag(buf, row, line)
        -- A reply an AI review drafted: the tag follows "(pending)".
        local tagged = M.PENDING_TAG .. " " .. M.AI_TAG
        local s = line:find(tagged, 1, true)
        if s then hl(buf, row, s + #M.PENDING_TAG, s - 1 + #tagged, "ReviewAiTag") end
      end
    elseif line == "(no notes)" then
      hl(buf, row, 0, #line, "ReviewMuted")
    end
  end
end

-- --------------------------------------------------- Note preview (float)

---Apply highlights for the note-preview float. `kinds[i]` classifies line i:
---"head" | "body" | "reply" | "label" | "removed" | "added" | "separator".
---
---Head lines have the same shape as a panel thread head, so they reuse
---highlight_thread_head verbatim (including its byte-safe handling of the
---multibyte icon prefix). Diff rows use hl_line so the DiffAdd / DiffDelete
---background spans the full float width.
---@param buf integer
---@param lines string[]
---@param kinds string[]
function M.apply_note_preview(buf, lines, kinds)
  for i, line in ipairs(lines) do
    local row = i - 1
    local kind = kinds[i]
    if kind == "head" then
      highlight_thread_head(buf, row, line)
      -- Trailing "· <relative date>" segment.
      local ds = line:find("·[^·]*$")
      if ds then hl(buf, row, ds - 1, #line, "ReviewDate") end
    elseif kind == "reply" then
      local marker = line:find("↳", 1, true)
      if marker then
        hl(buf, row, marker - 1, marker - 1 + #"↳", "ReviewReplyMarker")
        -- Tag sits right after the author, before the colon: "↳ @me (pending):"
        local ts = line:find(" " .. M.PENDING_TAG .. ":", 1, true)
        if ts then hl(buf, row, ts, ts + #M.PENDING_TAG, "ReviewPending") end
      end
      hl_pattern(buf, row, line, "@[%w_%-%.]+", "ReviewAuthor")
    elseif kind == "body" then
      hl_pattern(buf, row, line, "@[%w_%-%.]+", "ReviewAuthor")
    elseif kind == "removed" then
      hl_line(buf, row, "ReviewSuggestionDel")
    elseif kind == "added" then
      hl_line(buf, row, "ReviewSuggestionAdd")
    elseif kind == "label" then
      hl(buf, row, 0, #line, "ReviewSuggestionLabel")
    elseif kind == "separator" then
      hl(buf, row, 0, #line, "ReviewSeparator")
    end
  end
end

return M
