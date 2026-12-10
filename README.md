# lazyvcs.nvim

[![CI](https://github.com/Reddimus/lazyvcs.nvim/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Reddimus/lazyvcs.nvim/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Reddimus/lazyvcs.nvim)](https://github.com/Reddimus/lazyvcs.nvim/releases/latest)

Git and Subversion workflows in Neovim. Browse changes, edit diffs, compare
branches, stage files, commit, and follow blame. Works in vanilla Neovim and
AstroNvim on Linux, macOS, and Windows, without required Lua dependencies.

![Neovim with the LazyVCS sidebar listing staged, unstaged, and untracked files, beside a live diff of src/forecast.py: the Git index read-only in the middle and the editable file on the right, with added lines in green](.github/images/hero.webp)

## Install

Requires **Neovim 0.11+** and `git` or `svn`. Windows requires LuaJIT, included
in standard Neovim builds. A Nerd Font is optional.

For AstroNvim, save this as `lua/plugins/lazyvcs.lua`. With lazy.nvim, add the
inner spec to your plugin list:

```lua
return {
  {
    "Reddimus/lazyvcs.nvim",
    version = "^0.14",
    main = "lazyvcs",
    cmd = "LazyVCS",
    event = { "BufReadPost", "BufNewFile", "BufReadCmd lazyvcs://compare/*" },
    keys = {
      { "<leader>vs", "<cmd>LazyVCS<cr>", desc = "VCS sidebar" },
      { "<leader>vo", "<cmd>LazyVCS diff open<cr>", desc = "Live diff" },
      { "<leader>vc", "<cmd>LazyVCS compare<cr>", desc = "Compare branches" },
      { "<leader>vC", "<cmd>LazyVCS compare base<cr>", desc = "Choose base" },
      { "<leader>vb", "<cmd>LazyVCS blame toggle<cr>", desc = "Toggle blame" },
    },
    opts = {},
  },
}
```

Keep the events: they attach signs when files open and reload Compare buffers.
With native packages, call `require("lazyvcs").setup()` from your config.
Restart Neovim and run `:checkhealth lazyvcs`.

## Start here

Start Neovim in your project's working directory and open a file:

| Command                 | Use it to                                  |
| ----------------------- | ------------------------------------------ |
| `:LazyVCS`              | Browse repositories, files, and actions    |
| `:LazyVCS diff open`    | Edit beside the Git index or SVN BASE      |
| `:LazyVCS compare`      | Review changes across files                |
| `:LazyVCS patch`        | Copy or save the working directory's patch |
| `:LazyVCS blame toggle` | See who changed the current line           |

Press `<Tab>` after `:LazyVCS ` for completion. `:help lazyvcs-quickstart` has
the same list with links to each part of the manual.

```mermaid
flowchart LR
  accTitle: Ways into LazyVCS
  accDescr: From an open Git or SVN file, commands open the sidebar, live diff, Compare, patch, and blame. In the sidebar, Enter or l opens the live diff, C opens Compare, and c, b, and s commit, switch, and sync. In Compare, o or leader ve edits the real file.
  Editor["Open Git/SVN File"] --> Sidebar[":LazyVCS Sidebar"]
  Editor --> LiveDiff[":LazyVCS diff open"]
  Editor --> Compare[":LazyVCS compare"]
  Editor --> Patch[":LazyVCS patch"]
  Editor --> Blame[":LazyVCS blame"]
  Sidebar -->|"<CR> / l"| LiveDiff
  Sidebar -->|"C"| Compare
  Sidebar -->|"c / b / s"| Actions["Commit, Switch, Sync"]
  Compare -->|"o / <leader>ve"| EditBuf["Editable Worktree"]
```

![Animated tour in seven slides: a Python file with gutter signs, its live diff, the same diff beside the sidebar, Compare against main, an added file in Compare, the working-directory patch, and a blame float](.github/images/workflow.webp)

## Default keys

The `<leader>v` keys come from the install spec above. Everything else is mapped
only inside LazyVCS windows.

| Key                         | Sidebar                 | Live diff                   | Compare                      | Patch      |
| --------------------------- | ----------------------- | --------------------------- | ---------------------------- | ---------- |
| `<CR>`                      | open diff or expand     |                             | review file                  | open file  |
| `]v` / `[v`                 |                         | hunk                        | hunk                         | hunk       |
| `]b` / `[b`                 |                         |                             | file                         |            |
| `<leader>vr` / `va` / `vu`  |                         | revert, stage, unstage hunk |                              |            |
| `ga` / `gu` / `gr`          | stage, unstage, discard |                             |                              |            |
| `c` / `e`                   | commit, edit message    |                             | `e`: fit width               |            |
| `gm`                        | generate message        |                             |                              |            |
| `b`                         | switch branch or target |                             | choose base                  |            |
| `s` / `.`                   | sync, repo actions      |                             |                              |            |
| `C`                         | compare repository      |                             |                              |            |
| `P` / `o` / `p`             |                         |                             | preview, edit, metadata      |            |
| `<leader>vf` / `<leader>ve` |                         |                             | file list, edit (panes)      |            |
| `Y`                         |                         |                             |                              | copy patch |
| `R`                         | refresh                 |                             | refresh                      | rerun      |
| `?`                         | help                    |                             | help (`<leader>v?` in panes) |            |
| `q`                         | close                   | close                       | close (file list)            | close      |

In the commit message input, `gm` (normal mode) or `<C-g>` (insert mode)
generates a message; change them with `ai.commit_message.generate_key` and
`insert_generate_key`. The hunk, file, revert, close, and Compare pane keys can
be changed or disabled in `keymaps` and `compare.keymaps`. The sidebar keys,
including `gm`, are fixed.

## Sidebar

`:LazyVCS` opens a source-control sidebar for the working copy you are in and
any Git or SVN repositories nested below it. Each repository lists staged,
unstaged, untracked, and incoming changes, and keeps working while another one
syncs or commits.

![Animation: the sidebar lists a Git repository and an SVN working copy; ga stages src/forecast.py after a confirmation, e opens the commit message input, and c commits the staged files](.github/images/sidebar.webp)

| Key                | Action                                            |
| ------------------ | ------------------------------------------------- |
| `<CR>` / `l`       | Open the file's live diff, or expand a row        |
| `ga` / `gu` / `gr` | Stage / unstage (Git) or discard a file           |
| `c`                | Commit the repository                             |
| `b`                | Switch branch, tag, or SVN target                 |
| `s`                | Sync, pull, push, or SVN update                   |
| `.`                | Repository actions, including **Show Last Error** |

With nothing staged in Git, `c` offers to stage everything first. SVN commits
every versioned change in the working copy. More:
`:help lazyvcs-source-control`.

## Live diff and hunks

`:LazyVCS diff open` shows the base read-only on the left and your file,
editable, on the right (top screenshot). Git compares against the index, SVN
against BASE. Every Git and SVN buffer also gets gutter signs.

![Animation in a Python file with gutter signs: :LazyVCS preview shows the file's diff in a float, then :LazyVCS hunk revert removes an added function after a confirmation](.github/images/hunks.webp)

| Key or command         | Action                                             |
| ---------------------- | -------------------------------------------------- |
| `]v` / `[v`            | Next / previous hunk                               |
| `<leader>vr`           | Revert the hunk under the cursor                   |
| `q`                    | Close the live diff (`<leader>q` from the base)    |
| `:LazyVCS preview`     | Show the current file's changes in a float         |
| `:LazyVCS hunk revert` | Revert a hunk in any Git or SVN buffer             |
| `:LazyVCS hunk stage`  | Stage a hunk in Git; `<leader>va` in the live diff |
| `:LazyVCS files`       | Pick a changed file                                |

More: `:help lazyvcs-mappings` and `:help lazyvcs-inline-signs`.

## Compare

`:LazyVCS compare` reviews every change against a branch, commit, or SVN
`URL@revision`. For Git, the base is the common ancestor of HEAD and the branch
you choose. The right pane edits the real file, so `:write`, undo, and search
work as usual; the base stays read-only.

```mermaid
flowchart LR
  accTitle: What Compare shows
  accDescr: The base pane shows a read-only snapshot of the merge base of HEAD and the chosen branch. The worktree pane shows the real file, with your commits and your staged and saved changes. Writing the worktree pane saves those changes.
  Base["Merge base of HEAD<br/>and the chosen branch"] -->|"snapshot"| Left["Base pane<br/>read-only"]
  Base --> Yours["Your commits, staged<br/>and saved changes"]
  Yours --> Right["Worktree pane<br/>the real file"]
  Right -->|":write"| Yours
```

![Animation of Compare: choose main as the base, select src/forecast.py in the file list, review it with main on the left and the file on the right, rename a function in the right pane, and save to update the counts](.github/images/compare.webp)

| Key          | Action                                             |
| ------------ | -------------------------------------------------- |
| `<CR>`       | Review the file under the cursor (file list)       |
| `]v` / `[v`  | Next / previous hunk                               |
| `]b` / `[b`  | Next / previous file, keeping your position        |
| `<leader>vf` | Return to the file list                            |
| `b`          | Choose another base (file list)                    |
| `q`          | Close (file list; panes: `:LazyVCS compare close`) |

Added and deleted files collapse the missing side to a narrow strip; focus it to
expand it. Set `compare.editable = false` for a read-only review. More:
`:help lazyvcs-comparison`.

## Blame

Inline blame shows the author, date, and revision at the end of the cursor line.
The split shows the whole file and follows unsaved edits.

![Blame split listing the commit, author, and date of every line beside a Python file, with inline blame at the end of the cursor line](.github/images/blame.webp)

| Command                 | Action                                      |
| ----------------------- | ------------------------------------------- |
| `:LazyVCS blame toggle` | Turn inline blame on or off (remembered)    |
| `:LazyVCS blame split`  | Open or close full-file blame               |
| `:'<,'>LazyVCS blame`   | Report blame for the selected lines         |
| `:LazyVCS blame log`    | Show the commit or revision behind the line |

More: `:help lazyvcs-inline-signs` and `:help lazyvcs-blame-selection`.

## Patch

`:LazyVCS patch [path]` shows the saved Git or SVN changes under a directory,
including untracked files that are not ignored. A directory holding several
repositories gets one section per repository.

![Patch split showing one diff for every changed file in the working directory, above the file being edited](.github/images/patch.webp)

| Key             | Action                                         |
| --------------- | ---------------------------------------------- |
| `Y`             | Copy the whole patch (`"+Y` for the clipboard) |
| `<CR>` / `gf`   | Open the file at the line under the cursor     |
| `]v` / `[v`     | Next / previous hunk                           |
| `R`             | Rerun                                          |
| `:w file.patch` | Save the patch                                 |

Apply a saved patch with your VCS tools. More: `:help lazyvcs-patch`.

## Subversion

SVN working copies use the same sidebar, signs, live diff, Compare, blame, and
patch as Git. Live diff compares against BASE, Compare against any
`URL@revision`, and the sidebar lists incoming changes after a refresh.

![SVN working copy in the sidebar with local and remote changes, beside a BASE diff of config/thresholds.ini with inline blame](.github/images/svn.webp)

| Key or command     | Action                                       |
| ------------------ | -------------------------------------------- |
| `R` (sidebar)      | Refresh, including incoming changes          |
| `s` (sidebar)      | Pick **Update** to bring in incoming changes |
| `b` (sidebar)      | Switch to another branch, tag, or URL        |
| `:LazyVCS compare` | Compare against a repository `URL@revision`  |

When working copies nest, each file belongs to the innermost one:

```mermaid
flowchart LR
  accTitle: How LazyVCS picks Git or SVN for a file
  accDescr: For work/vendor/lib/parse.c, git rev-parse finds the root work/vendor/lib, and svn info, run only when svn is on PATH and a .svn folder sits above the file, finds the root work. The deepest root wins and Git wins a tie, so Git owns parse.c.
  File["work/vendor/lib/parse.c"] --> Git["git rev-parse<br/>root: work/vendor/lib"]
  File --> Svn["svn info, if svn is on PATH<br/>and .svn is above the file<br/>root: work"]
  Git --> Pick{"Deepest root wins,<br/>Git on a tie"}
  Svn --> Pick
  Pick --> Owner["Git owns parse.c"]
```

Needs the `svn` command-line client on `PATH`.

## AI commit messages

Press `gm` in the sidebar to draft a commit message from the selected
repository's changes. The default provider is
[CopilotChat.nvim](https://github.com/CopilotC-Nvim/CopilotChat.nvim);
`provider = "auto"` also tries the Claude, Codex, Gemini, and GitHub Copilot
CLIs. LazyVCS asks once per session before it sends a diff.

![Commit message input below the sidebar, filled with a generated message, with hints for gm and Ctrl-g to generate and Esc to cancel](.github/images/commit-message.webp)

| Key                    | Action                                |
| ---------------------- | ------------------------------------- |
| `gm` (sidebar)         | Generate a message for the repository |
| `e` (message row)      | Edit the commit message               |
| `gm` / `<C-g>` (input) | Generate in normal / insert mode      |
| `c` (sidebar)          | Commit                                |

Set `ai.commit_message.provider = "off"` to turn generation off.

## Configuration

`setup()` with no options uses the defaults. Pass only what you change:

```lua
require("lazyvcs").setup({})
```

A fuller example, with lazy.nvim's `opts` taking the same table:

```lua
require("lazyvcs").setup({
  base_window = { width = 0.4 }, -- live diff base pane: ratio or columns
  compare = { editable = true }, -- false keeps both Compare panes read-only
  keymaps = { next_hunk = "]v", prev_hunk = "[v", revert_hunk = "<leader>vr" },
  signs = { enabled = true },
  blame = { mode = "inline", format = "{author}, {date} - {revision_label}" },
  source_control = {
    width = 38,
    scan_depth = 3, -- how deep to look for nested repositories
    changes_view_mode = "tree", -- or "list"
    remote_refresh = "on_open", -- check remotes when the sidebar opens
  },
  patch = { include_untracked = true },
  ai = { commit_message = { provider = "auto" } },
})
```

Unknown keys are reported at startup. `:help lazyvcs-defaults` lists every
option. Optional integrations (gitsigns.nvim, snacks.nvim, fzf-lua, Resession)
are detected at runtime; see `:help lazyvcs-configuration`.

## Alternatives

LazyVCS covers everyday Git and SVN work: one sidebar for every repository,
editable diffs, and branch review. Other plugins go deeper on Git:

- [gitsigns.nvim](https://github.com/lewis6991/gitsigns.nvim) stages and
  previews single hunks. LazyVCS uses it for Git signs when it is installed, so
  the two work well together.
- [diffview.nvim](https://github.com/sindrets/diffview.nvim) adds file history
  and a three-way merge view, which LazyVCS does not have.
- [neogit](https://github.com/NeogitOrg/neogit) covers rebase, stash, and log in
  a Magit-style status buffer.
- [vim-fugitive](https://github.com/tpope/vim-fugitive) runs any Git command
  from Neovim.

If you use only Git and want history, merge, or rebase tools, start with one of
these; they can run alongside LazyVCS. Pick LazyVCS for SVN, many repositories
in one view, or editable branch review.

## Troubleshooting

- Run `:checkhealth lazyvcs`. It reports the Neovim version, whether `git` and
  `svn` are found, the sign source, integrations, and the commit-message
  provider.
- "svn executable not found": install the Subversion command-line client and
  make sure Neovim's `PATH` includes it. Git features keep working.
- A sidebar action failed: press `.` and choose **Show Last Error**.
- Signs look stale after running Git or SVN outside Neovim: run
  `:LazyVCS signs refresh`.
- Live diff and Compare hunk keys refuse `icase` in `'diffopt'`. Run
  `:set diffopt-=icase`.
- Windows: Neovim must be a standard LuaJIT build. SVN patches need ASCII
  repository-relative file names. Unicode file contents are fine.

[Contributing](CONTRIBUTING.md) · [Changelog](CHANGELOG.md) ·
[Security](SECURITY.md)
