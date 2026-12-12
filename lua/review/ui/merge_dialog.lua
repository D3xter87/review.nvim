-- The merge dialog: a form_dialog with five boxes and two actions, keys as
-- in every dialog (see review.ui.float).
--
-- Three boxes carry a value, shown on their line whether ticked or not:
--   "Edit commit title"        the first line of the merge (or squash)
--                              commit, opts.default_title to start with.
--   "Edit commit description"  everything below that line; nothing to start
--                              with unless opts.default_body is given.
--                              The two are independent -- either, both or
--                              neither. Unticked = whatever the forge would
--                              write there.
--   "Close issue on merge"     the issues to close, whatever the caller
--                              detected to start with, so it is always
--                              visible what would be closed.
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
---  default_title: string|nil,                      -- value of "Edit commit title"; sent only once ticked
---  default_body: string|nil,                       -- value of "Edit commit description"
---  close_issues: { refs: string[]|nil, checked: boolean|nil }|nil,  -- value / initial state of "Close issue on merge"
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

  return form_dialog.open({
    title = opts.title or "Merge MR",
    header = header,
    fields = {
      { id = "delete_source", kind = "checkbox", label = "Delete source branch",
        value = defaults.delete_source == true },
      { id = "squash", kind = "checkbox", label = "Squash commits",
        value = defaults.squash == true },
      { id = "edit_title", kind = "checkbox", label = "Edit commit title", value = false,
        input = {
          value = opts.default_title or "",
          prompt = "Merge commit title",
          -- A title is one line by definition: line breaks become spaces.
          single_line = true,
          off_note = "the forge default is used",
        } },
      { id = "edit_body", kind = "checkbox", label = "Edit commit description", value = false,
        input = {
          value = opts.default_body or "",
          prompt = "Merge commit description",
          off_note = "the forge default is used",
        } },
      { id = "close_issue", kind = "checkbox", label = "Close issue on merge",
        value = close_opts.checked == true and #refs > 0,
        input = {
          value = refs,
          prompt = "Issues to close (one per line)",
          filetype = "text",
          read = function(lines) return close_issue.parse_refs(table.concat(lines, "\n")) end,
          lines = function(value) return value end,
          show = function(value) return table.concat(value, ", ") end,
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
