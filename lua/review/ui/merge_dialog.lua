-- The merge dialog: a form_dialog with five boxes and two actions, keys as
-- in every dialog (see review.ui.float).
--
-- Three boxes carry a value, shown in the value column whether ticked or
-- not -- the title and the issues wrapped over up to two lines, the
-- description over four:
--   "Title"         the first line of the merge (or squash) commit.
--   "Description"   everything below that line.
--                   Both start empty: "(forge default)", what the forge
--                   writes itself. <CR> / e opens the input with the
--                   forge's own text for the current Squash choice
--                   (opts.commit_defaults; opts.default_title /
--                   default_body when it cannot be read); submitting it
--                   unchanged keeps the default. The two are independent
--                   -- either, both or neither.
--   "Close issues"  the issues to close, whatever the caller detected to
--                   start with, so it is always visible what would be
--                   closed.
-- <Space> ticks one with the value it shows (a box with no value stays
-- off); <CR> / e opens its input, and the box is ticked once something is
-- entered there. The action lines never ask anything more -- they merge
-- what is on screen.

local M = {}

local form_dialog = require("review.ui.form_dialog")
local close_issue = require("review.util.close_issue")

---@param opts {
---  title: string|nil,                              -- default "Merge MR"
---  header: string|string[]|nil,                    -- e.g. "feature -> develop"
---  defaults: { delete_source: boolean|nil, squash: boolean|nil }|nil,
---  commit_defaults: (fun(squash: boolean, cb: fun(d: { title: string, body: string }|nil)))|nil,
---                                                  -- the forge's own commit title / description
---  default_title: string|nil,                      -- "Title" prompt's start when the forge's is unknown
---  default_body: string|nil,                       -- "Description" prompt's start, likewise
---  close_issues: { refs: string[]|nil, checked: boolean|nil }|nil,  -- value / initial state of "Close issues"
---  blocked_reason: string|nil,                     -- shown in the header when present
---  on_submit: fun(action: "merge"|"auto_merge", choices: {
---    delete_source: boolean,
---    squash: boolean,
---    commit_title: string|nil,                     -- nil when its box is unticked
---    commit_body: string|nil,                      -- nil when its box is unticked
---    close_issues: string[],                       -- empty when the box is unticked
---  }),
---  on_cancel: (fun()) | nil,
---}
function M.open(opts)
  opts = opts or {}
  local close_opts = opts.close_issues or {}
  local refs = vim.deepcopy(close_opts.refs or {})
  local defaults = opts.defaults or {}

  local header = opts.header or {}
  if type(header) == "string" then header = { header } end
  header = vim.deepcopy(header)
  if opts.blocked_reason then table.insert(header, "! " .. opts.blocked_reason) end

  -- The forge's text for the Squash choice on screen, the caller's
  -- fallback when there is none.
  local function prefill(values, cb, part, fallback)
    if not opts.commit_defaults then return cb(fallback, false) end
    opts.commit_defaults(values.squash == true, function(d)
      local text = d and d[part]
      if text == nil or (part == "title" and text == "") then return cb(fallback, false) end
      cb(text, true)
    end)
  end

  return form_dialog.open({
    title = opts.title or "Merge MR",
    header = header,
    fields = {
      { id = "delete_source", kind = "checkbox", label = "Delete source branch",
        value = defaults.delete_source == true },
      { id = "squash", kind = "checkbox", label = "Squash commits",
        value = defaults.squash == true },
      { id = "edit_title", kind = "checkbox", label = "Title", value = false,
        input = {
          value = "",
          prefill = function(v, cb) prefill(v, cb, "title", opts.default_title) end,
          prompt = "Merge commit title",
          -- A title is one line by definition: line breaks become spaces.
          single_line = true,
          max_lines = 2,
          empty = "(forge default)",
          off_note = "the forge's commit title is used",
        } },
      { id = "edit_body", kind = "checkbox", label = "Description", value = false,
        input = {
          value = "",
          prefill = function(v, cb) prefill(v, cb, "body", opts.default_body) end,
          prompt = "Merge commit description",
          max_lines = 4,
          empty = "(forge default)",
          off_note = "the forge's commit description is used",
        } },
      { id = "close_issue", kind = "checkbox", label = "Close issues",
        value = close_opts.checked == true and #refs > 0,
        input = {
          value = refs,
          prompt = "Issues to close (one per line)",
          filetype = "text",
          read = function(lines) return close_issue.parse_refs(table.concat(lines, "\n")) end,
          lines = function(value) return value end,
          show = function(value) return table.concat(value, ", ") end,
          max_lines = 2,
        } },
    },
    actions = {
      { id = "merge",      label = "Merge now" },
      { id = "auto_merge", label = "Set auto-merge (after pipeline)" },
    },
    on_submit = function(action, v)
      opts.on_submit(action, {
        delete_source = v.delete_source == true,
        squash = v.squash == true,
        commit_title = v.edit_title or nil,
        commit_body = v.edit_body or nil,
        close_issues = v.close_issue and vim.deepcopy(v.close_issue) or {},
      })
    end,
    on_cancel = opts.on_cancel,
  })
end

return M
