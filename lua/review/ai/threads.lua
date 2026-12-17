-- The MR's existing conversation, as an AI review reads it.
--
-- Every thread -- published ones and the reviewer's own pending notes -- is
-- rendered as text, so the model does not repeat what was already said, sees
-- what was answered since, and can draft a reply where one is due. A thread
-- that can be answered carries a local alias (T1, T2, ...): the model names
-- that, never a forge id, and `by_alias` maps it back.
--
-- Like the diff, a thread is in whole or not at all: what does not fit
-- `max_bytes` is left out and reported, resolved threads first.

local M = {}

local discussion_util = require("review.util.discussion")

local function first_note(d)
  for _, n in ipairs(d.notes or {}) do
    if not n.system then return n end
  end
  return nil
end

---"path:line" of a thread, or what it is instead.
---@param d table
---@return string
function M.where(d)
  local first = first_note(d)
  local pos = first and first.position
  if type(pos) == "table" then
    -- A forge's JSON null is vim.NIL, which is truthy.
    local function val(v) if v ~= vim.NIL then return v end end
    local path = val(pos.new_path) or val(pos.old_path)
    if path then
      local new_line, old_line = val(pos.new_line), val(pos.old_line)
      return string.format("%s:%s%s", path, tostring(new_line or old_line or "?"),
        (new_line == nil and old_line ~= nil) and " (old side)" or "")
    end
  end
  if first and first.pending_kind == "summary" then return "review summary" end
  return "general"
end

---Can a pending reply be written into this thread? The same threads the
---panel's `a` accepts -- and on GitHub only inline ones: a reply to any
---other would be appended to the review's public summary.
---@param d table
---@param provider_name string|nil
---@return boolean
function M.replyable(d, provider_name)
  if d.pending or d.id == nil then return false end
  if provider_name == "github" then
    return d.kind == "inline" and d.thread_id ~= nil
  end
  return true
end

local function state_of(d)
  if d.pending then return "pending" end
  if not discussion_util.is_resolvable(d) then return "comment" end
  return discussion_util.is_resolved(d) and "resolved" or "open"
end

local function indent(text)
  local out = {}
  for _, line in ipairs(vim.split((text or ""):gsub("\r\n", "\n"), "\n", { plain = true })) do
    out[#out + 1] = "    " .. line
  end
  return table.concat(out, "\n")
end

---@class ReviewAiThreadsOpts
---@field provider_name string|nil
---@field author string|nil      the MR author's username
---@field me string|nil          the reviewer's username, when known
---@field ai_note_ids table|nil  pending notes an earlier AI review wrote
---@field max_bytes integer|nil

---@class ReviewAiThreads
---@field text string
---@field by_alias table<string, table>   alias -> discussion
---@field can_reply table<string, boolean>
---@field shown integer
---@field open integer
---@field omitted string[]   "where @author" of the threads left out
---@field bytes integer

---@param discussions table[]|nil
---@param opts ReviewAiThreadsOpts|nil
---@return ReviewAiThreads
function M.build(discussions, opts)
  opts = opts or {}
  local ai_ids = opts.ai_note_ids or {}

  local function who(note)
    local name = "@" .. tostring(note.author or "?")
    if note.pending then
      return name .. (ai_ids[note.id] and " (the reviewer; pending, drafted by an earlier AI review)"
        or " (the reviewer; pending, not published yet)")
    end
    if opts.me and note.author == opts.me then return name .. " (the reviewer)" end
    if opts.author and note.author == opts.author then return name .. " (author of the merge request)" end
    return name
  end

  local entries, n = {}, 0
  for _, d in ipairs(discussions or {}) do
    local first = first_note(d)
    if first then
      n = n + 1
      local alias = "T" .. n
      local state = state_of(d)
      local can_reply = M.replyable(d, opts.provider_name)
      local head = string.format("[%s] %s - %s", alias, M.where(d), ({
        pending = "the reviewer's pending note, not published yet (takes no reply)",
        comment = "comment",
        resolved = "resolved",
        open = "open",
      })[state])
      if not can_reply and not d.pending then
        head = head .. " (cannot be answered in a thread)"
      end
      local parts = { head }
      for _, note in ipairs(d.notes or {}) do
        if not note.system then
          parts[#parts + 1] = "  " .. who(note) .. ":"
          parts[#parts + 1] = indent(note.body)
        end
      end
      local text = table.concat(parts, "\n")
      entries[#entries + 1] = {
        alias = alias, d = d, text = text, bytes = #text + 2, state = state, can_reply = can_reply,
        label = string.format("%s @%s", M.where(d), tostring(first.author or "?")),
      }
    end
  end

  -- Over the budget: resolved threads go first, then plain comments, then
  -- open threads; within a kind the oldest first. Pending notes stay -- they
  -- are what keeps a second run from repeating the first.
  local budget = tonumber(opts.max_bytes) or math.huge
  local total = 0
  for _, e in ipairs(entries) do total = total + e.bytes end
  local dropped = {}
  if total > budget then
    for _, kind in ipairs({ "resolved", "comment", "open", "pending" }) do
      for _, e in ipairs(entries) do
        if total <= budget then break end
        if e.state == kind and not dropped[e] then
          dropped[e] = true
          total = total - e.bytes
        end
      end
    end
  end

  local out = { text = "", by_alias = {}, can_reply = {}, shown = 0, open = 0, omitted = {}, bytes = 0 }
  local texts = {}
  for _, e in ipairs(entries) do
    if dropped[e] then
      out.omitted[#out.omitted + 1] = e.label
    else
      texts[#texts + 1] = e.text
      out.by_alias[e.alias] = e.d
      out.can_reply[e.alias] = e.can_reply
      out.shown = out.shown + 1
      if e.state == "open" then out.open = out.open + 1 end
    end
  end
  out.text = table.concat(texts, "\n\n")
  out.bytes = #out.text
  return out
end

---The reviewer's username, read off their pending notes (a pending note is
---always the current user's). nil when there are none.
---@param discussions table[]|nil
---@return string|nil
function M.reviewer(discussions)
  for _, d in ipairs(discussions or {}) do
    for _, note in ipairs(d.notes or {}) do
      if note.pending and type(note.author) == "string" and note.author ~= "?" then
        return note.author
      end
    end
  end
  return nil
end

return M
