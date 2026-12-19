# review.nvim

End-to-end Merge Request / Pull Request review inside Neovim. Opens the
MR/PR diff under [diffview.nvim](https://github.com/sindrets/diffview.nvim),
adds a sliding bottom panel for commits / metadata / discussion threads,
and lets you approve, comment, suggest, resolve, merge — without leaving
the editor.

Supports **GitLab** (REST API v4) and **GitHub** (REST + minimal GraphQL)
with feature parity.

## What it does

- `:Review [branch|!iid]` opens diffview for the MR's `base...head` range
  in a new tab; bottom split shows commits / info / notes (rotating).
- Visual selection in the diff + `c` / `s` posts an inline comment or a
  suggestion (the suggestion's input is **prefilled with the selected
  code** so you just edit it).
- **Pending review** — `:ReviewStart`, then write as many comments,
  suggestions and replies as you like: they are held back as 📝 pending
  notes (GitLab draft notes / GitHub pending review, so they are in the
  browser too and survive a restart), editable and deletable. `:ReviewSubmit`
  publishes them all at once with an optional summary and a verdict
  (Comment / Approve / Request changes); `:ReviewDiscard` drops them.
- **AI review** — `:ReviewGlados` has an LLM read the MR's diff and leave
  its remarks as **pending notes**: line comments, one-click suggestions,
  replies in existing threads and general questions that you edit, delete
  and submit like your own — nothing is public before `:ReviewSubmit`.
  Plus a **private summary** (what the change does, where the risks are,
  where the conversation stands) in the panel's AI mode, kept on your
  machine and never sent to the forge. It reads the MR's conversation too,
  so it does not repeat what was said, and a later run picks up where the
  last one stopped: what the author answered, what changed. While it
  works, the AI panel shows what the model is doing — steps, tokens, the
  answer as it is written. Every line the model names is checked against
  the diff first. Built-in provider: the Claude Code
  CLI on your own login, without tools; others plug in through
  `ai.adapters`. Before anything is sent a **file picker** shows the MR's
  changed files as a tree with their sizes: tick the files (or whole
  directories) the review should read and see, as you tick, the size
  against the limit, the estimated input tokens and the estimated cost for
  the model — and whether the run fits. Unticked files are not sent; the
  model is told they were left out, and the summary lists them. Nothing is
  sent to the LLM until you confirm it — see `:help review-ai`.
- `:ReviewNotes` lists every comment / suggestion / review summary
  (GitHub merges issue + review comments + reviews into one stream).
  Resolve threads (`r` / `R`), reply (`a`), edit / delete, cursor-tracked
  auto-scroll as you move through the diff.
- `<leader>rp` on any line with a gutter icon opens a **float with the whole
  thread** — in the diff, *and* on your normal working-tree files in **any
  tab** while the review sits in a background tab (matched by the checked-out
  branch). Press again to move the cursor into it, then `r` toggles resolve
  and `a` replies; `q`/`<Esc>` closes. Suggestions render as a real `-`/`+`
  diff instead of a raw ` ```suggestion ` fence.
- `]r` / `[r` walk the **unresolved (❌) threads** straight from the code —
  current file first, then on into the next file that still has some,
  wrapping at the end. Works in the diff and while browsing the branch
  locally.
- `:ReviewInfo` shows title, target branch, pipeline, approvals, draft
  toggle, assignees, reviewers, labels, milestone, estimate + spent time
  (GitLab only), participants and the description — **one row per field**,
  label and value in two columns, so the panel shows them all at once and
  only the description runs below the fold — its markdown coloured, a
  `<br>` a line break, and no row wider than `panel.text_width` (120
  cells) however wide the screen. Each field is editable (`e` /
  `<CR>`) — text input or checkbox picker; `K` shows a field in full (every
  name of an approval rule, the whole description) in a float.
- Under **Target branch** the Info panel says how far the MR is behind its
  target and whether it still merges cleanly — `⚠ 3 commits behind main ·
  conflicts - :ReviewRebase` — counted by the local git against a freshly
  fetched origin/<target> (conflict detection needs git 2.38+), plus
  `rebase required` when the forge won't merge without one.
- The Info panel's **Approvals** field lists who approved and what is
  still required: on GitLab with approval rules, a row per rule with its
  state and the people who can still approve it; on GitHub, the approvers
  and the PR's review decision.
- The Info panel header carries an `auto-merge` marker while the MR is
  **armed for auto-merge** (merge once the pipeline / required checks pass).
  Arm or cancel it from `:ReviewMerge`. Works for auto-merges scheduled by
  anyone, not just from this plugin.
- Spent time is one input field prefilled with the current total, where the
  **sign picks the operation**: `1h30m` sets it, `+30m` adds, `-30m`
  subtracts, `0` clears. Reachable with `e` on the **Spent time** field
  or directly via `:ReviewTime [branch|!iid] [duration]` —
  `:ReviewTime +1h` logs an hour without opening the panel.
- Opt-in `spent_time_refs_line` keeps a smart-commit trailer at the bottom
  of the MR description in sync with the total: `refs PROJ-123-FEAT #time
  1h 30m` (source branch uppercased). Edited in place, never duplicated,
  and removed when the total hits zero.
- `:ReviewMerge` opens a merge dialog with **Title / Description / Close
  issues / Delete source branch / Squash** checkboxes and **Merge now /
  Set auto-merge** actions. The commit title and description start as the
  forge's default; `<CR>` / `e` opens the forge's own text (the project's
  merge or squash template) to change.
- `:ReviewCreate [target]` opens an MR/PR from the checked-out branch in a
  dialog: **Target / Title / Description / Milestone / Assignees (you) /
  Reviewers / Labels / Draft / Open review after create** (plus **Delete
  source branch / Squash** on GitLab). Above them: the MR's commits and
  diffstat, how far behind the target it is and whether it conflicts with
  it, counted again for every target you pick. The target defaults to the
  branch yours came from — read from the reflog, else the nearest branch
  on origin — and `<CR>` on it picks another. The branch must be pushed
  already; the plugin never pushes. The new link goes to the clipboard.
  The starting title can come from your own function (`create.title`),
  e.g. a commit convention with the ticket key taken from the branch name.
- `:ReviewClose` takes an optional farewell comment and can **delete the
  source branch** on the remote along with the close (not offered for
  forks or default / protected branches).
- **One layout and one set of keys in every dialog**: the branches on
  top, then the values (text, choices), then the checkboxes, then the `▶`
  actions. `<Space>` only toggles, `<CR>` / `e` edits (a box with a value
  is ticked and its value edited), `<CR>` on `▶` runs the action, `<Esc>`
  / `q` cancels — listed in each float's footer. One dialog, picker and
  text input at a time in a tabpage: a command run twice never puts a
  second, blank float over the one you are filling in.
- **Close issue on merge** writes a closing line per issue (`Closes
  PROJ-123`, `Closes #12`) into the MR/PR description right before merging,
  so the merge closes the issue too — on GitLab and GitHub alike. The issue
  is prefilled when the source branch spells its number (`issue-12`,
  `12-fix-login`), otherwise you type it; `<CR>` on the box lets you
  replace it, remove it or add more. The line itself is
  `close_issue.template`, and the `close_issue.detect` /
  `close_issue.on_merged` hooks let an issue
  tracker plugin or your own function supply the issues and react once the
  merge lands.
- **CI/CD of the MR/PR**: the Info panel's **Pipeline** field sums up its
  pipeline (`✗ failed · 12/15 ok · failed: lint`), and the **Pipeline**
  panel mode lists the jobs by stage — `<CR>` retries / plays / cancels a
  job, `L` shows its log, `o` / `O` open the job / pipeline page, `B` your
  CI plugin's own view. Out of the box it reads the status from the forge
  API (GitHub: the head commit's checks); jobs, actions and logs come from
  a CI/CD plugin you plug in through `ci.adapter` — the feature itself needs
  none. `require("review").current()` tells other plugins which MR/PR the
  current tab reviews, e.g. so `:Cicd` there defaults to its branch. See
  `:help review-ci`.
- `:ReviewApprove`, `:ReviewRevoke`, `:ReviewMerge`, `:ReviewClose`,
  `:ReviewOpen` all accept an optional `[branch|!iid]` argument so you
  can act on any MR/PR without losing the active review session.

## Quick example

```vim
git checkout feature/login

:Review                    " start a review session for the current branch

" bottom panel
:ReviewInfo                " switch panel to MR info — press 'e' on a field
:ReviewCommits             " switch to commits — <CR> opens commit diff, K its message
:ReviewNotes               " switch to discussion threads

" inside the diff window, in visual mode:
c                          " add a line/range comment
s                          " add a suggestion (input pre-filled with code)

" or collect them first and send them together
:ReviewStart               " from now on c / s / replies are pending notes
:ReviewSubmit              " verdict + optional summary, publishes them all
:ReviewDiscard             " ...or throw the pending notes away

" let an LLM draft the review (this is what sends the diff to the LLM)
:ReviewGlados              " file picker (what to send, what it costs), then
                           " pending notes + a private summary in the AI panel
:ReviewGlados sonnet       " ...with this model
:ReviewGlados !319         " ...of that MR (or a branch); opens its session
:ReviewGlados!             " ...without the picker

" actions on the active MR
:ReviewApprove             " approve
:ReviewMerge               " open merge dialog
:ReviewClose               " close MR (optional farewell comment, delete branch)

" open an MR/PR from the checked-out branch (pushed already)
:ReviewCreate              " target = the branch it came from; :ReviewCreate main to pick

" out-of-band actions on a different MR — session stays open
:ReviewApprove !319
:ReviewMerge feature/foo
```

End the session with `q` in the bottom panel or by closing the diffview
tab.

## Installation

`lazy.nvim`:

```lua
{
  "D3xter87/review.nvim",
  dependencies = { "sindrets/diffview.nvim" },
  cmd = {
    "Review", "ReviewOpen",
    "ReviewApprove", "ReviewRevoke",
    "ReviewStart", "ReviewSubmit", "ReviewDiscard", "ReviewGlados",
    "ReviewInfo", "ReviewCommits", "ReviewNotes",
    "ReviewMerge", "ReviewCreate", "ReviewClose", "ReviewTime",
  },
  opts = {},
}
```

Requirements:

- Neovim 0.10+
- system `curl` on PATH
- a personal access token for the forge (see Authentication)
- optional, for AI reviews: the [Claude Code](https://claude.com/claude-code)
  CLI on PATH and signed in (or your own adapter)

## Authentication

Token lookup, first hit wins:

1. `opts.providers.<name>.token` from `setup()`.
2. `~/.netrc` (or `%USERPROFILE%\_netrc` on Windows). For `github.com`
   the host is `api.github.com`:
   ```
   machine api.github.com
     login   <ignored>
     password ghp_XXXXXXXXXXXXXXXX
   ```
3. Environment variables `$GITLAB_TOKEN` / `$GITHUB_TOKEN`.

Required scopes:

- **GitLab**: `api` (write access for approve / merge / comment).
- **GitHub**: `repo` for private, `public_repo` for public. The same
  token is used for REST and GraphQL.

## Example configuration

```lua
require("review").setup({
  providers = {
    -- explicit per-provider override; rarely needed
    -- gitlab = { token = vim.env.WORK_GITLAB_TOKEN },
  },

  host_providers = {
    -- force a provider for hostnames the heuristics miss
    -- ["ghes.example.com"] = "github",
    -- ["ci.intranet"]      = "gitlab",
  },

  host_schemes = {
    -- override the API URL scheme (e.g. self-hosted GitLab on plain HTTP)
    -- ["gitlab.intranet"] = "http",
  },

  host_bases = {
    -- full API base URL override (useful for GitHub Enterprise);
    -- the GraphQL endpoint is derived automatically as <base>/graphql
    -- ["ghes.example.com"] = "https://ghes.example.com/api/v3",
  },

  panel = {
    height = 12,       -- bottom panel height in lines
    text_width = 120,  -- widest row of text in Info / Notes / AI, in cells;
                       -- longer text continues on the next row. 0 = the
                       -- panel's whole width
  },

  -- Float with the thread anchored to the cursor's line.
  note_preview = {
    key         = "<leader>rp",  -- false = don't map anything
    border      = "rounded",
    max_width   = 80,
    max_height  = 20,
    resolve_key = "r",  -- inside the float: toggle resolve
    reply_key   = "a",  -- inside the float: reply
  },

  -- Jump between unresolved (❌) threads from the code.
  notes_nav = {
    next = "]r",
    prev = "[r",
  },

  -- Notification verbosity. "quiet" (default) only shows event
  -- confirmations ("!42 merged"), warnings and errors. "verbose" also
  -- shows progress chatter ("looking up MRs...", "merging...").
  notify = "quiet",

  -- Background watcher for scheduled auto-merges.
  auto_merge_watcher = {
    enabled          = true,
    poll_interval_ms = 30 * 1000,         -- 30 seconds
    timeout_ms       = 60 * 60 * 1000,    -- 1 hour
  },

  -- Once a merge lands (now or via auto-merge): if the merged branch is
  -- still checked out locally, switch to the branch it was merged into and
  -- fast-forward it to origin. false = stay.
  merge = {
    checkout_target = true,
  },

  -- :ReviewCreate's starting title: a function returning your own (team
  -- convention, ticket key from the branch...), nil = built-in — see
  -- :help review-create-title.
  create = {
    title = nil,  -- fun(info): string|nil
  },

  -- Mirror the total spent time into a "refs <BRANCH> #time <total>"
  -- trailer at the bottom of the MR description. Off by default.
  spent_time_refs_line = {
    enabled = false,
  },

  -- Line written into the description, once per issue, by "Close issue on
  -- merge" in the :ReviewMerge dialog. %s = the issue (PROJ-123, #12).
  -- detect / on_merged are optional hooks for another plugin or your own
  -- function — see :help review-close-issue.
  close_issue = {
    template  = "Closes %s",
    detect    = nil,  -- fun(info): string[]|string|nil  what to prefill
    on_merged = nil,  -- fun(info)  runs once the MR/PR has merged
  },

  -- CI/CD: Info "Pipeline" field + Pipeline panel mode. adapter = nil
  -- reads the status from the forge API; a CI/CD plugin plugs in its jobs,
  -- actions and logs here — see :help review-ci.
  ci = {
    enabled = true,
    adapter = nil,  -- { name, fetch(target, cb), run?, log?, open? }
    poll_interval_ms = 15000,  -- while it runs and the panel is on screen
  },

  -- AI review (:ReviewGlados): pending notes + a private summary. Only a
  -- run started by hand sends anything (the MR's title, description,
  -- commit subjects, diff and notes) to the LLM provider. See :help review-ai.
  ai = {
    enabled  = true,      -- false = no AI panel mode, a run refuses
    provider = "claude",  -- provider and model both set: no question
    model    = nil,       -- nil = pick from `models` each time
    ask      = false,     -- true = always ask, starting on the above
    select   = "always",  -- file picker before :ReviewGlados sends anything:
                          -- "always" | "over_limit" | "never" (in the AI
                          -- panel r = over the limit only, R = always)
    max_diff_bytes = 400 * 1024,  -- limit of the diff sent; 0 = none
    max_cost_usd   = 3,   -- limit of a run's estimated cost; 0 = none
    models   = { claude = { "opus", "sonnet", "haiku", "fable" } },
    adapters = {},        -- other LLMs: { name = { run = fun(request, cb) } }
    instructions = nil,   -- your guidelines: string | fun(target): string
    language     = nil,   -- of the private summary; the notes follow the MR
    threads      = true,  -- the MR's notes (other people's too) as context:
                          -- no repeats, replies drafted in threads, later
                          -- runs continue; false = the diff alone
    summary_max_age_days = 30,  -- for summaries whose MR can't be checked
  },
})
```

## Multi-session

Each `:Review` opens an independent session in its own tab — you can have
many running at once (one per MR/PR). Subcommands without arguments
operate on the session in the focused tab. Subcommands with an argument
(`!iid` or `branch`) act "out-of-band" on the targeted MR without
touching whatever session is already open.

UI commands (`:ReviewInfo` / `:ReviewCommits` / `:ReviewNotes`) double as
shortcuts for "open this MR with that panel up front":

```vim
:ReviewNotes !100   " if !100 has a session, focus its tab + switch panel;
                    " otherwise start a new session pre-set to Notes mode.
```

## Commands at a glance

| Command          | What it does                                             |
|------------------|----------------------------------------------------------|
| `:Review [arg]`  | Start a review session for ANY MR state (opened/closed/merged); HEAD / branch / `!<iid>`. |
| `:ReviewOpen`    | Reopen a closed MR/PR and start a session.               |
| `:ReviewApprove` | Approve. Without arg targets the active session or picks from current branch. |
| `:ReviewRevoke`  | Revoke approval (GitHub: dismiss your latest APPROVED review). |
| `:ReviewStart`   | Start a pending review: comments, suggestions and replies are held back as pending notes. |
| `:ReviewSubmit`  | Publish all pending notes at once: verdict (Comment / Approve / Request changes) + optional summary. |
| `:ReviewDiscard` | Delete all pending notes without publishing anything.    |
| `:ReviewGlados`  | AI review: an LLM's remarks as pending notes, plus a private summary in the AI panel. A file picker first shows what would be sent and what it costs. `:ReviewGlados <model>` picks the model, a `branch` / `!<iid>` the MR, `:ReviewGlados!` skips the picker. |
| `:ReviewMerge`   | Open merge dialog (squash / delete src / close issue / auto-merge). |
| `:ReviewRebase`  | Rebase `origin/<source>` onto `origin/<target>` + push back (worktree, local branches untouched); an open review of the MR reloads on the new head. |
| `:ReviewWeb`     | Open MR/PR in the default browser (works for any state). |
| `:ReviewRequest` | List open MRs/PRs where you're a requested reviewer, then open one. |
| `:ReviewMine`    | List your own open MRs/PRs (assignee or author), then open one. |
| `:ReviewCreate`  | Open an MR/PR from the checked-out branch; target defaults to the branch it came from, `:ReviewCreate <target>` overrides. Never pushes. |
| `:ReviewClose`   | Close MR with an optional farewell comment; optionally delete its source branch on the remote. |
| `:ReviewTime`    | Spent time. Sign picks the op: `1h` sets, `+1h` adds, `-1h` subtracts, `0` clears. No arg → prompt prefilled with the current total. GitLab only. |
| `:ReviewInfo`    | Bottom panel — MR metadata, one editable field per row; the description wrapped with its markdown coloured and `<br>` as line breaks. |
| `:ReviewCommits` | Bottom panel — commits with diff stats, author and date; `<CR>` opens commit diff, `K` shows the full message. |
| `:ReviewNotes`   | Bottom panel — every thread / note / suggestion, bodies wrapped to the panel with their markdown coloured. |

Notes panel keys: `<CR>` jump · `a` reply · `c` global · `d` delete ·
`e` edit · `r` toggle resolve · `R` toggle resolve all · `s` cycle sort ·
`P` start review · `S` submit review · `X` discard review · `q` end review.

Pending review: once started (`:ReviewStart` / `P`) it stays on until you
submit or discard it — it never switches itself off, so a comment cannot go
public by surprise — and it switches itself on when the MR already holds
pending notes of yours (from the browser or an earlier session). The input
title says `[pending review]`, the winbar shows `REVIEW · N pending`.
GitLab needs the Draft Notes API; on GitHub a global comment written in
review mode becomes part of the review's single summary, and approving goes
through `:ReviewSubmit` while the pending review exists. Details:
`:help review-pending`.

Always-on panel keys (any mode): `]` next mode · `[` prev mode · `q` end
review. Mode order: info → pipeline → commits → notes → ai (wraps; pipeline
and ai are left out with `ci.enabled` / `ai.enabled` = false). AI panel keys: `r` run
an AI review · `X` cancel the running one. The summary is a markdown buffer
(filetype `review-ai`): treesitter highlights it, and a markdown renderer
such as render-markdown.nvim draws it once the filetype is in its
`file_types` (`:help review-panel-ai`).

Notes use native vim folds (`za`/`zo`/`zc`/`zM`/`zR`). Default is "all
collapsed"; cursor movement in the diffview windows auto-expands the
single thread anchored to the current line and collapses everything else.
Sort modes cycled with `s`: status (unresolved first, default) → file →
date → author.

Diff visual-mode keys: `c` line comment · `s` suggestion (prefilled with
selected code).

Note preview (`<leader>rp`, configurable via `note_preview.key`): float with
the full thread, available wherever a gutter icon is — diff buffers, and your
working-tree files in any tab while the review runs in a background tab
(which review applies is decided by the checked-out branch, so a second
unrelated session can't bleed into it). First press opens it without stealing
the cursor, second press moves into it, `q`/`<Esc>` closes; moving the cursor
in the origin window dismisses it. Suggestions are shown as a `-`/`+` diff,
with the replaced lines read from the MR's head commit (never from a
possibly-dirty working-tree buffer).

Inside the float: `r` toggles resolve on the thread under the cursor (it
re-renders in place, so ❌ → ✅ happens in front of you), `a` replies. Edit
and delete stay panel-only.

Unresolved-thread navigation: `]r` / `[r` (`notes_nav.next` / `.prev`) stop
only on ❌ threads, ordered by file then line, continuing into the next file
that still has some and wrapping at the end.

Icons in panel + gutter:
- 💬 non-resolvable note (issue / review / global) — informational
- ❌ resolvable thread, unresolved
- ✅ resolvable thread, fully resolved
- 📝 pending note of a review you have not submitted yet (only you see it);
  tagged `(ai)` in the Notes panel when an AI review wrote it

## Help

After installation:

```vim
:help review
```

## License

MIT — see [LICENSE](./LICENSE).
