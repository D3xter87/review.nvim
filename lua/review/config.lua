local M = {}

local defaults = {
  -- Per-provider explicit token override (rarely useful — see |review-auth|).
  providers = {
    -- gitlab = { token = "glpat-..." },
    -- github = { token = "ghp-..." },
  },

  -- Force a provider for hostnames the heuristics miss.
  host_providers = {
    -- ["ghes.example.com"] = "github",
    -- ["ci.intranet"]      = "gitlab",
  },

  -- Override the API URL scheme per host.
  host_schemes = {
    -- ["gitlab.intranet"] = "http",
  },

  -- Full base URL override (GitHub Enterprise).
  host_bases = {
    -- ["ghes.example.com"] = "https://ghes.example.com/api/v3",
  },

  -- Bottom panel layout.
  panel = {
    height = 12,
    -- The widest a row of text gets in the Info, Notes and AI modes, in
    -- cells: what is longer continues on the next row, so a wide screen does
    -- not make for lines too long to read. A panel narrower than this breaks
    -- at its own width. 0 = the panel's whole width; never under 40.
    text_width = 120,
  },

  -- Read-only float showing the discussion thread anchored to the cursor's
  -- line — available wherever a gutter icon is (diff buffers and working-tree
  -- files of the session). Press the key again to move the cursor INTO the
  -- float; `q` / <Esc> closes it, as does moving the cursor in the origin
  -- window. The mapping is buffer-local and only lives for the duration of a
  -- review session, so it never shadows your own key outside one.
  note_preview = {
    key        = "<leader>rp",  -- false = don't map anything
    border     = "rounded",
    max_width  = 80,
    max_height = 20,
    -- Acted on the thread under the cursor INSIDE the float (so they only
    -- exist once you've pressed `key` a second time to step into it). Named
    -- after their Notes-panel equivalents on purpose. false = don't map.
    resolve_key = "r",   -- toggle resolve on the thread under the cursor
    reply_key   = "a",   -- reply to it
  },

  -- Jump between UNRESOLVED threads (the ❌ ones) without leaving the code.
  -- Walks the current file first, then the next file of the MR that still has
  -- unresolved threads, wrapping at the end. See |review-notes-nav|.
  notes_nav = {
    next = "]r",  -- false = don't map
    prev = "[r",
  },

  -- Notification verbosity:
  --   "quiet"   (default) — only event confirmations ("!42 merged"),
  --                         warnings, and errors. Progress chatter
  --                         ("looking up MRs...", "merging...") is hidden.
  --   "verbose"           — also show progress messages.
  notify = "quiet",

  -- Background watcher started after :ReviewMerge → "Set auto-merge".
  -- Polls the MR until it merges, gets cancelled (pipeline failure / manual
  -- cancel), or the timeout elapses. Survives review-session teardown so
  -- the user gets the verdict regardless of editor state.
  auto_merge_watcher = {
    enabled         = true,         -- master switch — false disables polling
    poll_interval_ms = 30 * 1000,   -- delay between MR refresh polls
    timeout_ms       = 60 * 60 * 1000,  -- give up after 1 h
  },

  -- :ReviewMerge, once the merge lands ("Merge now", or auto-merge completing
  -- while the watcher runs). When the merged MR/PR's source branch is still
  -- the one checked out locally, `checkout_target` switches to its target
  -- branch and fast-forwards it to origin, so you aren't left on a finished
  -- branch. false = stay where you are.
  merge = {
    checkout_target = true,
  },

  -- :ReviewCreate. `title(info)` -> the title the dialog starts with: a
  -- string replaces the built-in one, nil keeps it. info = { branch, target,
  -- commits = { { subject, body }, ... }, title = <built-in title>,
  -- provider }. Built-in: one commit gives its subject, more the branch name.
  -- See |review-create-title|.
  create = {
    title = nil,
  },

  -- Mirror the MR's total spent time into a trailer line at the very bottom of
  -- the description: "refs PROJ-123-FEAT #time 1h 30m" — the source branch
  -- uppercased, plus the current total. Rewritten after every :ReviewTime /
  -- panel "Spent time" edit, removed when the total hits zero. Off by default
  -- — `refs ... #time ...` is an issue-tracker convention, not a GitLab one.
  spent_time_refs_line = {
    enabled = false,
  },

  -- "Close issues" in the :ReviewMerge dialog adds one line per issue
  -- to the MR/PR description before merging. `template` is that line, with
  -- %s standing for the issue reference (PROJ-123, #12). The default is the
  -- closing keyword GitLab and GitHub both understand; change it when your
  -- tracker integration expects something else. See |review-close-issue|.
  --
  -- The two hooks are how another plugin (an issue tracker, say) or your own
  -- function takes part; the plugin depends on neither:
  --   detect(info)     -> what to prefill the list with: a list of references
  --                       or a string, {} for "nothing", nil for the built-in
  --                       guess (an issue number in the branch name).
  --                       info = { branch, mr, provider }
  --   on_merged(info)  -> called once the MR/PR has actually merged with the
  --                       box ticked. info = { refs, mr, provider }
  close_issue = {
    template  = "Closes %s",
    detect    = nil,
    on_merged = nil,
  },

  -- CI/CD of the MR/PR: a "Pipeline" field in the Info panel and a
  -- Pipeline panel mode with the jobs. See |review-ci|.
  --
  -- `adapter` is how a CI/CD plugin (or your own function) takes part; the
  -- CI feature needs none. nil = built-in: the pipeline's status, read
  -- through the MR/PR API (GitHub: its checks as rows), and the browser.
  -- A table with:
  --   name                  shown in the Pipeline panel's title
  --   fetch(target, cb)     required. cb(pipeline|nil, err)
  --   run(target, job, cb)  <CR> on a job: its `job.action`. cb(ok, err)
  --   log(target, job)      L on a job
  --   open(target)          B: the plugin's own pipeline UI
  -- target = require("review").current() of the session; pipeline =
  --   { status, web_url, jobs = { { name, stage, status, duration,
  --     web_url, action, action_label }, ... } }
  ci = {
    enabled = true,
    adapter = nil,
    -- Poll while the pipeline is running and the Info / Pipeline panel is on
    -- screen. 0 = never (refresh with `r` in the Pipeline panel).
    poll_interval_ms = 15 * 1000,
  },

  -- AI review of the MR/PR: an LLM reads the diff and leaves its remarks as
  -- PENDING notes (line comments, suggestions, general questions) for you to
  -- edit, delete and submit, plus a summary that stays on this machine. See
  -- |review-ai|.
  --
  -- Nothing leaves the machine until a review is run by hand (:ReviewGlados,
  -- or `r` / `R` in the AI panel) -- and, where the file picker comes up
  -- first (`select`), until it is confirmed: only then are the MR's title,
  -- description, commit subjects, diff and (`threads`) its notes sent to the
  -- LLM provider. `enabled = false` takes the feature away -- no AI panel
  -- mode, and a run refuses.
  ai = {
    enabled = true,
    -- Who reviews. With `provider` and `model` both set the review starts
    -- without asking; a missing one is asked for, and `ask = true` always
    -- asks, starting on these values.
    provider = "claude",
    model = nil,
    ask = false,
    -- What the model picker offers, per provider. The built-in "claude"
    -- takes whatever `claude --model` takes: an alias or a full model name.
    models = {
      claude = { "opus", "sonnet", "haiku", "fable" },
    },
    -- More providers, or a replacement for the built-in one:
    --   adapters = { myllm = { run = function(request, cb) ... end } }
    -- See |review-ai-adapter|.
    adapters = {},
    -- Your own guidelines for the reviewer, added to the prompt: a string,
    -- or fun(target): string|nil with target = require("review").current().
    instructions = nil,
    -- The MR's conversation as context: its threads (other people's notes
    -- included) and your pending notes are sent along with the diff, so the
    -- model does not repeat what was said, sees what was answered since an
    -- earlier run, and can draft replies in the threads -- pending ones,
    -- like everything else it writes. false = the diff alone, no replies.
    threads = true,
    -- Threads beyond this many bytes of text are left out (resolved ones
    -- first) and named in the summary.
    max_threads_bytes = 100 * 1024,
    -- Language of the private summary ("Polish", "pl", ...). nil = the
    -- language of the MR. The notes themselves are always written in the
    -- language of the MR's title / description: they are for its author.
    language = nil,
    -- Summaries are kept in stdpath("state")/review/ai and deleted once
    -- their MR is merged or closed. One whose MR can no longer be asked
    -- about (no access, project gone) is deleted after this many days;
    -- 0 = never.
    summary_max_age_days = 30,
    -- The file picker (|review-ai-select|): a tree of the changed files to
    -- tick the ones to review, with the size, the estimated tokens and the
    -- estimated cost of what is ticked. When a run started with
    -- :ReviewGlados (or ai_review.run() from Lua) shows it first:
    --   "always"      every time
    --   "over_limit"  only when the diff does not fit the limits below
    --   "never"       not at all: files beyond `max_diff_bytes` are left
    --                 out, a run over `max_cost_usd` refuses
    -- The AI panel's keys do not ask: `r` is "over_limit", `R` "always".
    select = "always",
    -- The limits a review has to fit, unless the picker's "Ignore the
    -- limits" is ticked for that one run.
    -- The diff sent, in bytes. Without the picker, files beyond it are left
    -- out of the review and named in the summary. Nothing is ever cut in
    -- the middle. 0 = no limit.
    max_diff_bytes = 400 * 1024,
    -- The estimated cost of a run in USD, at list prices -- known when the
    -- provider can price the model (the built-in one: `claude.prices`), not
    -- checked otherwise. 0 = no limit.
    max_cost_usd = 3,
    -- Bytes of prompt to a token, for the estimate before a run.
    bytes_per_token = 3,
    -- Files never sent (globs; one without a "/" matches the file name).
    -- Binary files are left out as well.
    exclude = {
      "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "Cargo.lock",
      "poetry.lock", "uv.lock", "composer.lock", "Gemfile.lock", "go.sum",
      "lazy-lock.json", "*.min.js", "*.min.css", "*.map",
    },
    -- The built-in provider: the Claude Code CLI, run headless and without
    -- tools, on your own Claude Code login.
    claude = {
      cmd = "claude",
      effort = nil,                -- nil = the CLI's default
      timeout_ms = 15 * 60 * 1000,
      -- For the cost estimate before a run: USD per million tokens, by
      -- model -- a name `claude --model` takes, or a part of one ("opus"
      -- prices "claude-opus-..." too; the longest match wins):
      --   prices = { opus = { input = 4, output = 20, cache_read = 0.2 } }
      -- Added to the built-in list prices of the default models (see
      -- review.ai.claude), an entry replacing the built-in one of its name.
      prices = {},
      -- What a run is assumed to write: the answer and the thinking before
      -- it, in tokens. The estimate adds them at the output price.
      estimate_output_tokens = 30000,
    },
  },

  debug = false,
}

local options = vim.deepcopy(defaults)

function M.setup(opts)
  opts = opts or {}
  options = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts)
  -- Lists are values, not something to merge item by item (Neovim before
  -- 0.11 did): what the user gave replaces the default whole.
  local ai = type(opts.ai) == "table" and opts.ai or {}
  if type(ai.exclude) == "table" then options.ai.exclude = vim.deepcopy(ai.exclude) end
  for name, list in pairs(type(ai.models) == "table" and ai.models or {}) do
    if type(list) == "table" then options.ai.models[name] = vim.deepcopy(list) end
  end
end

function M.get()
  return options
end

return M
