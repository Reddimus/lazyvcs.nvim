# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.18.2] - 2026-12-27

### Fixed

- `:LazyVCS conflicts choose` now accepts table rows and comparisons that
  resemble incomplete conflict markers. It also protects another conflict's
  divider or base marker when both ends fall outside the preview scan.
- Detect Git and SVN again if a missing command returns on the same `PATH`. An
  explicit refresh retries immediately. Failed lookups expire after five
  seconds.
- Find SVN working copies through links even when the target directory name
  contains literal text such as `$HOME`.
- Stop Discard if a directory link points to a different file, the repository
  changes after the prompt or a missing command makes ownership uncertain.
- Stage and unstage hunks in the Git index shown in the sidebar diff when two
  repositories share a worktree. Buffer signs use the file's own index.
- Moving the cursor no longer cancels a queued hunk. Changes to the file, index
  or worktree still stop the write. Unstage also checks HEAD.
- Warn when older Git versions silently skip a new file in a nested worktree.
- Keep the current comparison open when an existing buffer belongs to a
  different hard link or symlink.

## [0.18.1] - 2026-12-26

### Fixed

- Stage top-of-file deletions and `noendofline` trailing-newline hunks cleanly
  with `:LazyVCS hunk stage`, refuse hunk staging and unstaging on Git-filtered
  files so clean filters are never bypassed, and reject concurrent or stale hunk
  staging runs when the buffer, window, or index base changes.
- Prevent `:LazyVCS conflicts choose` from removing dividers or base markers of
  crossing conflicts near the 1,000-line / 1 MiB scan window boundary, and match
  label-less CRLF conflict markers in Unix buffers during `conflicts next`,
  `prev`, and `list`.
- Detect intent-to-add entries recreated over committed empty files so Discard
  does not overwrite unindexed edits, guard whole-file SVN revert against
  obstructing directories and Windows directory symlinks or junctions, and
  exclude case-insensitive `.GIT`/`.SVN` administration directory aliases during
  untracked SVN traversal and patch export.
- Restore live diff winbars across file transfers, pause transitions, and
  Resession saves; keep Compare pane restoration from modifying foreign preview
  buffers; preserve diff filler ownership across highlight namespace switches
  and buffer swaps; release retired gutter sign state payloads; and attach signs
  to visible non-current splits on delayed `setup()`.
- Clean up private Copilot CLI context attachments after child exit on
  cancellation or setup failure, keep directory completion working inside paths
  containing `|`, and preserve `/` and Windows drive roots when expanding `~`.
- Harden CI Mini.nvim checkout error handling on Windows and eliminate tight
  test wait races (#218, #219, #220, #224).

## [0.18.0] - 2026-12-11

### Added

- `:LazyVCS conflicts preview` shows both sides of the conflict under the
  cursor, including unsaved edits and the common base when present. Add
  `complete` to `conflicts next`, `prev`, or `list` to find complete conflicts
  with custom marker widths.
- `:LazyVCS conflicts choose` lets you keep ours, theirs, or both in one
  undoable buffer edit. It never saves, stages, or marks a conflict resolved.
- Native packages can use the smaller `lazyvcs.nvim-v0.18.0.zip` release asset
  with the plugin, help and license. A SHA-256 checksum accompanies it.

## [0.17.0] - 2026-12-11

### Added

- `:LazyVCS conflicts` lists unresolved Git or SVN conflicts. Select a file to
  edit it without staging it or marking it resolved. Use `next`, `prev` or
  `list` to find opening markers in the current buffer.
- During slow multi-repository refreshes, the sidebar shows how many status
  checks have finished.

### Fixed

- The install examples selected 0.14.x, which lacks hunk staging. Change
  `version` to `"*"` and run `:Lazy update lazyvcs.nvim` to follow stable tags.

## [0.16.1] - 2026-12-10

### Fixed

- Memory no longer grows with each sign refresh. Every refresh kept its copy of
  the file and its base, so a long session on a large file kept growing.

### Changed

- The first signs on a large Git file appear about a third sooner, because
  `git check-attr` runs beside the base read and blob bases skip an extra hash.
- Opening a file no longer loads Compare, sidebar, or blame split code. With
  `blame.mode = "off"`, opening a file loads no blame code at all.

## [0.16.0] - 2026-12-10

### Added

- `:LazyVCS hunk stage` stages the Git hunk under the cursor, and
  `:LazyVCS hunk unstage` unstages it. A range such as `:'<,'>` covers every
  hunk it touches. In the live diff, `<leader>va` and `<leader>vu` run them
  (`keymaps.stage_hunk` and `keymaps.unstage_hunk`). With gitsigns.nvim
  attached, staging uses its `stage_hunk`. SVN has no index, so both commands
  say so and change nothing.

### Changed

- `setup()` without options loads 3 lazyvcs modules and skips option checks,
  since the defaults are already valid. The Resession integration loads only
  when Resession does.
- README images are lossless WebP, about half their previous size.
- The README's sidebar, hunk, and Compare screenshots are now short animations
  with key captions. New diagrams show what Compare compares and how a file
  nested in both Git and SVN picks its backend, and every image and diagram has
  a description for screen readers.
- Each test group may run for 20 minutes on every platform, so slower Linux
  machines no longer time out.
- The test suite is about 10% shorter: cases share setup and teardown helpers,
  and stubs are restored even when a case fails.
- Files outside any SVN working copy no longer run `svn info` when svn is
  installed, which makes the first signs on a Git file about 8 ms faster.
- About 1,000 lines of runtime code are simpler: Git and SVN share root lookup,
  and blame windows, sidebar actions, and commands share their plumbing.

## [0.15.0] - 2026-12-10

### Changed

- Startup is faster: `setup()` loads 5 lazyvcs modules instead of 30, and each
  feature loads the first time it is used. Without `svn`, repository lookups no
  longer load the SVN backend.
- The README shows a screenshot and the main keys for each feature, and
  `:help lazyvcs-quickstart` covers first use.
- Large modules are split so no runtime file is over 1,000 lines, and the Git
  and SVN backends share one documented contract (`backends/types.lua`).

## [0.14.3] - 2026-12-10

### Changed

- CI tests Neovim 0.13.0.

### Fixed

- When Git or SVN fails while looking for a repository, the error now says why
  instead of only "No Git or SVN working copy found".
- Tests no longer fail one after another when an earlier Compare test fails
  before closing its view. Several slow-machine timeouts are longer, and the XML
  speed check uses the fastest of several runs.

## [0.14.2] - 2026-12-03

### Added

- Add regression tests in `tests/spec_audit_v0142.lua`.

### Changed

- Fetch, Pull, Sync, and Git commits no longer run a second `git fetch` when
  they finish.
- An SVN sidebar refresh fills expanded changes from the same `svn status` read
  instead of running it twice.
- Opening an SVN change from the sidebar reads its base file once instead of
  twice.

### Fixed

- Git commit details from blame treat a revision that starts with `-` as a
  revision, never as a command option.
- Compare checks execute bits the way Git does: only the owner bit counts, and
  none count when `core.filemode` is false.
- Returning to a live-diff file before the next file loads keeps its diff.
- Hunk jumps stop with a warning when a live-diff pane has been replaced.
- Changing the sidebar folder cancels its background reads, branch lookups, and
  pending commit, discard, and switch prompts for the old folder.
- Saving a file through a symlinked path refreshes its repository.
- Repeated hunk commands while the repository is still loading run only once.
- Reloading a blame split stops the previous refresh first.
- When another plugin takes the patch buffer's name first, Patch closes its
  window and shows a warning instead of an error.
- SVN added and replaced files show an empty base side, and SVN property and Git
  conflict-base reads now time out.
- Paths at the filesystem root no longer gain a second `/`.
- SVN XML output no longer decodes `&#0;` into a NUL character.
- A path that contains the text `ENOENT` is no longer treated as missing.
- Command-line path completion lists directories on file systems that do not
  report entry types.
- CopilotChat commit messages work with a single-table `curl` call.

## [0.14.1] - 2026-11-28

### Added

- Add regression tests in `tests/spec_audit_v0141.lua` covering alignment
  caching, Compare worktree refresh and cancellation, sign waiter flushing,
  blame split reuse, SVN revision argument forwarding and literal path handling,
  stream bounds and truncation checks, sidebar highlights and cancel matching,
  and remote-refresh flows.
- Document `:LazyVCS sidebar cancel [path]` and bare `:LazyVCS sidebar <path>`
  in `doc/lazyvcs.txt`, and align `stylua --check lua plugin tests` and JS
  review-fallback test instructions in `CONTRIBUTING.md` and
  `.github/pull_request_template.md`.

### Changed

- Reduce redundant git/file scanning and text allocations across `align.lua`,
  `patch.lua`, `blame_selection.lua`, `backends/comparison.lua`,
  `backends/compare_git.lua`, and `source_control/model.lua`, and consolidate
  bounded stream capture across `util.lua`, `backends/task.lua`, and
  `source_control/switch.lua`.
- Harden `.github/workflows/verify.yml` (`stylua` check on `plugin/`,
  `python3-pexpect` on Ubuntu, earlier macOS Python E2E venv setup), add
  explicit `permissions: {}` in `.github/workflows/claude-review.yml`, fix SSH
  `namespaces="git"` in `.github/allowed_signers`, and replace fixed sleeps with
  condition polling across E2E and MiniTest specs.

### Fixed

- Guard async/scheduled callbacks and teardown paths in `actions.lua`, `fs.lua`,
  `compare_text.lua`, `compare_view.lua`, `backends/svn.lua`, `model.lua`,
  `jobs.lua`, `copilotchat.lua`, `ops.lua`, and `native.lua`, and clean up
  `libuv` handles and adopted transport files cleanly on cancellation or
  failure.
- Preserve literal `~` paths and exact buffer matching across `layout.lua`,
  `util.lua`, `backends/init.lua`, `backends/svn.lua`,
  `backends/compare_svn.lua`, `backends/svn_untracked.lua`,
  `compare_worktree.lua`, `ops.lua`, and `native.lua`, and add `--` separators
  before SVN working-copy targets.
- Fix Compare worktree/navigation cache invalidation and fallback recovery,
  split-window blame reuse and empty buffer name guards, `signs.lua` waiter
  flushing and size-limit error gating, `layout.lua` false-valued window-option
  preservation, and sidebar help/highlight refresh and reload guards
  (`native.lua`, `switch.lua`, `ops.lua`, `window_controls.lua`).
- Disable background tool installers (`nvim-treesitter`, `mason*`) in AstroNvim
  E2E runs (`tests/e2e/integrations_init.lua`) and forward `LAZYVCS_REQUIRE_SVN`
  in `tests/e2e/ubuntu-native.sh`.

## [0.14.0] - 2026-11-28

### Added

- Enforce `LAZYVCS_REQUIRE_SVN=1` in CI and expose structured SVN tool
  availability diagnostics in `tests/helpers.lua` (`svn_on_path` and
  `require_svn`), including Windows quoted `PATH` recovery
  ([#187](https://github.com/Reddimus/lazyvcs.nvim/issues/187)).
- Add regression test coverage in `tests/spec_audit_v0140.lua` across SVN tool
  gates, empty `mapleader` window controls, `fzf-lua` close callbacks, sidebar
  guards/error surfacing, chunked comparison file reads, blame cleanup, patch
  buffer listing, and collapsed Compare absent rails.
- Add animated workflow tour (`.github/images/workflow.gif`) and updated
  Compare/Patch screenshots in `README.md` alongside updated contributor docs.

### Changed

- Update documented plugin version spec (`^0.14`), security support range
  (`0.14.x`), and contributor architecture guide (`CONTRIBUTING.md`).
- Run JS fallback unit tests and Python syntax checks in
  `.github/workflows/verify.yml`, and use monotonic deadlines and condition
  polling in test wait helpers.

### Fixed

- Stop the untracked Discard timeout test from failing on a heavily loaded host
  ([#189](https://github.com/Reddimus/lazyvcs.nvim/issues/189)).
- Guard option-like manual SVN switch targets with `--`, keep literal local
  `WCPATH` arguments free of peg `@` suffixes, surface non-missing `svn ls`
  errors, avoid fake `trunk` fallback on failed `svn info`, and support
  `status_timeout_ms = 0` unbounded waits in SVN status/origin commands.
- Wrap all remaining `vim.schedule` callbacks in `util.safe_callback`, guard
  empty `mapleader` in `window_controls.lua`, trigger `fzf-lua` cancel callbacks
  via `on_close`, read comparison files cleanly in loops to EOF, and fix Compare
  help popup sizing/wrapping and collapsed absent-rail winbars.
- Fix `source_control` prompt wrapping spaces in `confirm.lua`, include
  `sync.fetch_error` in **Show Last Error**, handle `DT_UNKNOWN` entries via
  `lstat`, count SVN conflicts consistently, clean up unused transport files on
  early failure, and harden cancel/reload handling across `ops.lua`,
  `input.lua`, `native.lua`, and `blame.lua`.

## [0.13.5] - 2026-11-23

### Fixed

- Avoid restarting an obsolete live-diff base read when a debounced refresh
  fires after a buffer is renamed and before automatic cleanup completes.

## [0.13.4] - 2026-11-22

### Fixed

- Fail closed when checking nested `.svn` or `.git` administrative markers
  during SVN untracked traversal, instead of scanning into a nested repository
  on non-`ENOENT` stat errors.

## [0.13.3] - 2026-11-20

### Fixed

- Work on Neovim 0.13. Blame, selected-line reports, and Compare notice unsaved
  changes through `OptionSet modified`, which replaced `BufModifiedSet`, and
  helper processes no longer need the removed `-ll` interpreter.
- Let a push, commit, or other change finish when Neovim exits while it is still
  running, even if it prints output afterwards.
- Restore a conflicted file whose name starts with `:` when you Discard it,
  instead of deleting it.
- Allow SVN Discard again after cancelling one while it checks the file.
- Discard and revert files under a top-level SVN directory named `^`.
- Show blame in uncommitted SVN directory copies opened through a symlinked
  path.
- Restore a window's highlight namespace when a live diff or Compare pane closes
  after its buffer changed.

### Security

- Start AI commit-message CLI providers outside the repository, so agent
  settings and hooks supplied by a repository are not loaded.

## [0.13.2] - 2026-11-03

### Fixed

- Clean up Windows request files using absolute paths and exact file IDs.

- Refresh comparison counts and recreated-file state after saves and reloads.
- Preserve hidden repository selections and locks held by another view.
- Skip stale queued work when cancellation starts a newer request.
- Keep SVN properties out of text counts and hunk navigation, and show copied
  files' base content.
- Read SVN blame files asynchronously within the byte limit; preserve supplied
  buffer text.
- Decode XML entities once so literal SVN filenames stay intact.
- Disable Git text conversion helpers while collecting AI commit context.
- Report live-diff alignment only while its windows remain eligible.
- Report compatibility-canary failures, support ARM64 E2E installs, and publish
  prereleases correctly.
- Check Markdown reference links and images without treating code examples as
  links.

## [0.13.1] - 2026-10-31

### Fixed

- Fix empty Patch views when EditorConfig is enabled, including in AstroNvim.

## [0.13.0] - 2026-10-31

### Added

- Subdued hatched filler in Compare and live diff, directional removal colors,
  and labels for added, deleted, empty, and intent-to-add files. Customize the
  presentation with `diff_style` or keep the editor's native diff style.
  Confirmed absent sides shrink to a narrow rail so the present file gets more
  space. Focus the rail to expand it, or disable `compare.collapse_absent` or
  `base_window.collapse_absent` to keep normal pane sizes.

- `:LazyVCS patch [path]` opens a copyable Git or SVN patch, with untracked
  files and a Lua callback API. Windows SVN requires ASCII repository-relative
  paths to avoid native encoding changes; file content remains unchanged.
  Untracked SVN paths with ASCII control bytes report an error.

### Fixed

- Discover SVN working copies under Unicode roots and load their ignore rules
  using relative paths.
- Keep SVN paths beginning `^/` local when loading ignores and exporting
  patches.

## [0.12.2] - 2026-10-31

### Fixed

- Protect intent-to-add, untracked and ignored contents during Discard,
  including stale staged rows, deletions and both paths of a rename.
- On Git conflicts, Discard restores HEAD in the index and working tree,
  removing paths absent from HEAD.
- Revalidate queued mutations, branch destinations and incomplete repository
  status before changing files, commits or remotes.
- Refresh live bases and hunks after staging, saving, option changes and pending
  file transfers. Keep cancelled or superseded reads from reclaiming a view.
- Match hunk navigation and revert to the invoking cursor and supported native
  diff settings. Preserve encoded text, BOMs and final-newline changes.
- Preserve editable Compare buffers, jumps, folds and focus through refresh,
  recovery and layout changes. Route picker selections to normal editors, keep
  global leader mappings usable, and let `h` collapse sidebar repository rows.
- Align blame splits with winbars, folds, filler and virtual lines. Preserve
  attribution across Git renames and SVN copied-directory history.
- Keep large repository listings usable. Handle SVN directory properties,
  ignored files, obstructed externals and nested Git working copies.
- Preserve sidebar selection, commit drafts and preferences after refresh,
  cancellation or failed discovery. Keep newer drafts when an earlier commit
  finishes, and show failed reads with a retry action.
- Keep confirmation text visible. Reject duplicate mappings and AI keys that
  replace commit or cancellation controls. Report provider failures without
  partial messages.
- Restore scoped highlights, parser settings and window options when views
  close. Bound asynchronous workers, caches and temporary-file cleanup.
- Keep Git commands in the selected repository while preserving ordinary hook,
  pathspec and locale behavior. Reject unsafe filesystem replacements.
- Reject signalled or incomplete test groups, isolate fixture state, and verify
  the exact signed release commit before publishing it.

### Changed

- Add advisory Greptile configuration, workflow security checks and stricter Lua
  diagnostics.
- Move macOS CI to `macos-15` and pin the Windows Subversion download.

## [0.12.1] - 2026-10-23

### Fixed

- Keep Compare's diff mode, scroll binding, and `WORKTREE` label out of the
  editor window that `o`, `<leader>ve`, and picker selections open, and out of
  windows that open a file after Compare moved on from it or closed. Compare now
  resets a pane before it releases a file or closes, and removes the diff mode
  and label an edit action's window copies from the live pane, keeping that
  window's own bindings. A window with its own diff for the file, such as a user
  diff or a live diff, keeps it. Picker restoration does not save copied pane
  bindings as user options, and transferring a live diff clears a copied Compare
  label before the live diff saves it.
- Close Compare without resetting windows it does not own: other windows in its
  tab and a picker preview in a pane keep their options and folds, also when
  Compare recovers from the deletion of the file it showed. A preview's own diff
  ends in the pane. A session sourced from the Compare tab keeps the layout it
  restores there. Its departing panes release their state even when the session
  closes sibling panes first.
- Keep a Compare buffer when part of it is written over its file, as with
  `:1,1write!` or `:write >> %`.
- Keep Compare's pane labels and the file list's winbar, hints, and cursor out
  of a file a picker previews in a pane or the sidebar, and show the latest pane
  label when a picker cancels a preview in a pane.
- Keep a Compare buffer and its undo history when one command edits and saves
  it, such as `:%s/old/new/ | write`, or a macro edits and undoes it. Writing a
  copy with `:write {file}`, `:bdelete`, and a reread from another tab leave an
  untouched buffer private.
- Keep an untouched Compare buffer out of the buffer list when `:checktime` or
  `autoread` rereads it, while still keeping an edit made right before or after
  the reread.
- Restore a paused live diff that returns to its file before the next file
  loads, instead of leaving "Loading comparison..." in the base pane, and keep
  that file's cursor and scroll position, or the position a command such as
  `:cnext` or `:edit +N` chose on return. A retry with `:LazyVCS diff refresh`,
  `:write`, or `:edit!` still resumes when another window event arrives while
  the base loads.
- Keep diff mode in another live diff when a paused view sharing its buffer
  resumes on a supported file.
- Restore `]v`, `[v`, and hunk revert when a live diff returns to its file
  before a pending transfer finishes, and keep them in a live diff and its
  splits when a paused view shows the same buffer in that tab.

### Removed

- The synchronous `is_versioned()`, `changed_files()`, and `load()` helpers of
  the internal `lazyvcs.backends` module, which no code called. The 0.4.0 entry
  that listed them described the internal backend interface, not a supported
  API: the documented Lua API is `require("lazyvcs")`. Code that called them can
  use `is_versioned_async()` and `changed_files_async()`, which do not block the
  editor.

### Changed

- Scope note: Compare resets pane state only on its own paths. Windows it does
  not open, such as a split of a pane, follow Neovim's rules for diff windows;
  the README lists these limits.
- Use `vim.text.diff` in the threaded diff worker when available, keeping
  `vim.diff` for Neovim 0.11.
- Document the complete default configuration, commit-message provider names and
  `"off"`, `:LazyVCS blame selection`, and the sidebar `?` key. The README and
  help install specs now match.

## [0.12.0] - 2026-10-22

### Added

- Edit real working files in Compare's right pane, with ordinary undo, save,
  language support, and hunk navigation through unsaved changes. Set
  `compare.editable = false` for read-only snapshots.
- Pause live diffs on unsupported files and resume when buffer cycling reaches a
  supported file, without repeated symlink notifications.

### Fixed

- Scope review controls to the focused window when real buffers are shared with
  ordinary editors or another diff.
- Preserve started Windows mutations after Neovim exits while retaining explicit
  process-tree cancellation.

## [0.11.7] - 2026-10-20

### Fixed

- Keep SVN comparisons available when Subversion cannot summarize a file
  replaced by a directory. Preserve both node kinds, child rows, properties, and
  comparisons against older revisions or another branch.

## [0.11.6] - 2026-10-19

### Fixed

- Preserve SVN blame after saved insertions and deletions. Unchanged lines keep
  their committed history when local edits move them, including edits that keep
  the same line count. Stop reporting an unsupported line format for these
  edits.

## [0.11.5] - 2026-10-17

### Fixed

- Stop leftover CopilotChat curl processes after successful commit message
  generation.
- Remove CopilotChat request files, which contain the diff, after cancellation,
  timeout, or failure.
- Stop running CopilotChat requests when Neovim exits.
- Avoid retaining generated sidebar rows in undo history.
- Reflow sidebar filenames and metadata after resizing.
- Restore expanded changes after refresh and make load prompts actionable.
- Refresh sibling sidebar rows and job badges after repository actions.
- Revert only the confirmed hunk when gitsigns uses linematch.
- Resume native signs after staging resolved conflicts or smaller replacement
  bases.
- Keep the editor responsive while previewing large native hunks.
- Show signs for files exactly at `signs.max_file_bytes` without a final
  newline.
- Preserve significant saved whitespace edits in Compare blame on older Git.
- Restore inherited source options when closing split blame and preserve user
  overrides.
- Cancel pending selection blame after further unsaved source edits.
- Reject UCS-2 blame captures containing characters above U+FFFF.
- Keep all unresolved Git conflict pairs classified as conflicts in the
  changed-files picker.
- Show SVN node replacements as one path with before and after node kinds.
- Allow SVN property review when binary or oversized content has no text
  preview.
- Stop listing a clean SVN root as a property change in Compare.
- Show Compare snapshots in their own encodings, including Git
  `working-tree-encoding` files.
- Preserve custom namespace global-only highlight links during diffs.
- Keep closed nested folds when Resession saves live diffs.
- Interpret fractional absolute base widths as columns.
- Release read-only diff sessions when their panes display another buffer.
- Protect commit message files while active or preserved commands still need
  them.
- Preserve literal dollar signs in completed sidebar paths.
- Preserve preferences when another editor atomically replaces their state file.
- Refuse tracked-file Discard when a directory, nested repository, Windows
  junction or special file obstructs a restore target, while still restoring
  submodule pointers. SVN on Windows also refuses directory symlinks, which
  Subversion cannot replace.

## [0.11.4] - 2026-10-16

### Fixed

- Remove CRLF artifacts from SVN comparison metadata, including Windows XML
  output, while preserving property values and file-content bytes.
- Make untracked-file Discard reject directory replacements and delete only the
  selected file or symlink.
- Discover SVN switch targets below the repository root, including repositories
  named trunk, branches, or tags.
- Preserve literal SVN branch and tag names containing percent signs, spaces,
  and non-ASCII text.
- Handle leading-dash Git remote names in Push, Publish, Pull, and Sync.
- Store sidebar Git commit messages as UTF-8 when repository settings declare a
  legacy encoding.
- Transfer, refresh or close live diffs after buffer unload, deletion, wipeout
  and reload without E565, and let `:LazyVCS diff close` finish a failed
  cleanup.
- Keep delayed live diff opens in their originating window and preserve focus.
- Update wrapped diff padding after wrap and break option changes, including
  global showbreak, and clear it when wrapping stops.
- Avoid repeated fold scans when Resession saves several live diffs in one tab.
- Keep expanded sidebar rows visible when editor folding is enabled.
- Honor the initial sidebar width beside fixed-width windows.
- Retain known SVN incoming changes across sidebar reopening and tabs.
- Cancel AI generation in commit inputs with repository work and allow retry.
- Stop CopilotChat transport processes on cancellation and timeout.
- Revert SVN files whose names begin with `-`, including names containing `@`.
- Keep incoming SVN additions read-only when a local untracked file has the same
  name.
- Reject Git hunk reverts when attribute conversion changes the effective base
  text.
- Show pinned, nonrecursive SVN directory properties and property-only file
  metadata.
- Allow sparse Git previews and SVN property patches to use the full 1 MiB
  limit.
- Open feasible stacked Compare layouts and clean up failed construction.
- Resolve sidebar directory symlinks before parent traversal on POSIX and use
  native path semantics on Windows.
- Preserve BOM-shaped content in legacy encodings and reject invalid UCS-4
  values safely.
- Terminate editor restore descendants on explicit Windows cancellation while
  preserving shutdown behavior.
- Reject Git clean filters that remove or reorder blame rows while preserving
  whitespace cleaners and ident expansion.
- Keep blame splits open with short or empty uncommitted labels.
- Cancel pending line history when the source cursor moves.
- Reject SVN blame encodings with incompatible line boundaries or undecodable
  BASE.
- Revert gitsigns hunks against the settled index: wait for pending LazyVCS
  index changes and refreshed gitsigns hunks, and reject confirmations whose
  base changed. Large files keep reverting through gitsigns.
- Resume native gutter signs after gitsigns detaches.
- Refresh custom theme colors when highlight namespaces are reused or
  colorschemes change.

## [0.11.3] - 2026-10-16

### Fixed

- Switch Git branches that share names with tags and retain real refs ending in
  `/HEAD`. Report incomplete target lists and release loading state on close.
- Switch generated SVN targets containing literal `@` characters while
  preserving manual peg syntax.
- Fix Codex commit-message generation failing when `exec` rejects the approval
  option.
- Preserve submitted and newer AI commit drafts, and cancel superseded
  generation on sidebar close, path changes, or repository cancellation.
- Make confirmation controls work after Insert-mode `<C-o>` commands.
- Commit long Git and SVN messages through private temporary files instead of
  process arguments.
- Collect SVN status context from paths containing `@`, report failed context
  commands, and schedule AI context commands within repository worker limits.
- Finish blame toggles when the state directory cannot be created.
- Preserve sidebar preferences across editors working on different projects and
  ignore malformed saved layout fields.
- Render control characters in sidebar filenames safely, keep failed renders
  read-only, and show distinct tree basenames in narrow sidebars.
- Include the enclosing repository when discovery also finds nested checkouts.
- Reopen displaced sidebars and cancel previews whose sidebar or destination has
  closed or changed. Keep delayed opens in their originating tab.
- Preserve loaded sidebar details during background refresh and retain SVN
  incoming files for expansion and preview.
- Keep cached status and SVN incoming rows when changing sidebar sort or
  clean-repository visibility.
- Honor automatic remote-refresh intervals across sidebar reopenings and tabs.
- Warn about deleted Git upstreams and keep their repositories visible.
- Open changed Git submodules as read-only commit patches.
- Attribute SVN directory-external changes to their own working copies and
  preserve commit drafts after SVN no-op commits.
- Preserve committed blame for encoded files, BOMs, and missing final newlines,
  including unsaved edits and saved Compare snapshots.
- Refresh inline blame after unloading or rereading a file and reject stale
  results after file-format changes.
- Align blame splits when they open and reload. Temporarily disable source
  wrapping and folding, then restore their previous settings on close.
- Keep multiline selection-blame errors readable in a protected report.
- Preserve linked colors when diff panes reuse a custom highlight namespace.
- Keep window color mappings active after closing a diff and remove semantic
  overlays copied into other windows.
- Keep Compare picker selections and pane contents consistent when a preview
  finishes or a pane replacement fails.
- Ignore previews after a Compare pane closes and report file-read callback
  errors without interrupting the editor.
- Preview omitted sparse-checkout files from the Git index without creating
  working-tree files.
- Show properties on added SVN files and keep text previews available when
  optional property patches exceed the preview limit.
- Resume native signs after oversized buffers shrink below the size limit.
- Keep standalone hunk commands and previews available with signs disabled.
- Dispatch the first hunk command after asynchronous repository discovery.
- Use native hunk fallback when gitsigns has no usable state for the buffer.
- Show the ordinary deletion glyph for content removed below the first line.
- Reload native sign bases after LazyVCS staging, commits, and base changes.
- Reject revert confirmations after the native base generation changes.
- Release sign bases and pending work when buffers unload.
- Handle small editors and failed preview windows without errors or buffer
  leaks.
- Compare clean Git ident files in checkout form without running external
  filters.
- Run large native sign comparisons off the editor thread.
- Preserve literal Git index filenames, renamed paths, untracked files in new
  directories, and whitespace in Git and SVN checkout roots.
- Redetect repository ownership on explicit refresh and buffer events, and
  recover from deleted repositories without probes on cursor movement.
- Include SVN property changes in the file picker, filter clean external
  markers, and open replacement and directory-property previews correctly.
- Load incoming SVN previews from the selected entry's escaped URL, including
  switched subtrees and incoming additions.
- Match SVN ignore rules within untracked directories and switched subtrees.
- Reduce SVN XML parsing and Git retained-file discovery overhead, and avoid
  stalls when truncating blame metadata with long combining-character sequences.
- Validate native sign glyphs, clamp sign priority, and reject mutation timeouts
  that round down to zero.
- Show multiline job errors in the profile, escape directory completion paths,
  and keep forced Git color codes out of revision logs.
- Keep Neo-tree and other plugin windows intact when choosing sidebar diff
  destinations.
- Save original editor window options through Resession while live diff is open.
- Terminate command descendants after timeout or cancellation so inherited
  output pipes cannot strand scheduler workers.
- Stop running read and background commands and discard queued work when Neovim
  exits. On Linux and macOS, running repository mutations are left to finish.
- Fail Git and SVN commands without waiting for terminal credential prompts.

## [0.11.2] - 2026-10-16

### Fixed

- Restore the selected nested entry after a checkout moves behind a symlink,
  preserving edits in files with the same basename. Refuse discard when the
  repository entry cannot be verified.
- Preserve literal `$NAME` text in repository paths when opening and saving
  changes, including paths inside repository roots that contain dollar signs.
- Recover inline blame after directory changes, follow the active cursor when a
  file appears in multiple windows, and expand the default revision label.
- Reload open blame splits after unsaved edits and keep reopened splits alive
  when cleanup from the previous split finishes.
- Resolve line history from unsaved contents, bound Git blame to the current
  line, and cancel pending history when its source changes or closes.
- Cancel replaced selection reports and preserve windows reused for other
  buffers.
- Preserve SVN author names containing spaces and display Git blame metadata as
  UTF-8 regardless of the repository log-output encoding.
- Confirm the highlighted popup choice after normal cursor or mouse movement.
- Push to the configured upstream, including local branches and remote names
  containing slashes.
- Stop Pull and Sync if the checked-out branch changes during fetch or queueing.
- Unstage and discard both paths of staged renames, and preserve later working
  edits when unstaging added files.
- Refresh unmodified file buffers after sidebar Discard.
- Restore descendants when discarding deleted SVN directories, and guard unsaved
  buffers throughout that subtree.
- Check out the selected tag even when its name starts with a dash or matches a
  local branch.
- Isolate CopilotChat commit generation from selections, chat history, tools,
  and file directives in diffs. Reject unsupported client versions.
- Cancel hunk and whole-file reverts after the invoking context changes, and
  identify the whole-file target in its confirmation.
- Invalidate cached hunk bases after buffer renames and reject stale loads.
- Report no hunks for unchanged CRLF, BOM, Latin-1, and UTF-16 files, and
  preserve their line endings and encoding in native hunk reverts.
- Keep Git blame history for unchanged lines of CRLF files in inline blame,
  blame splits, line history, and selection reports.
- Refuse editable hunk bases from Git or SVN symlinks, including entry changes
  during confirmation.
- Detect and revert final-newline changes and distinguish empty files from blank
  lines.
- Select deletion hunks only at their displayed anchors.

## [0.11.1] - 2026-10-16

### Fixed

- Keep diff, blame, and sidebar window settings local so file pickers and newly
  opened windows do not inherit pane bindings.
- Remove outgoing Compare snapshots from diff mode before switching files,
  preventing incorrect highlighting and E96 after reviewing several files.
- Stop the blame split from leaving an empty listed buffer behind each time it
  opens.
- Preserve live-diff bindings, folds, and views when focus moves between panes,
  floats, or tabs. Follow buffer changes in the editable window in place,
  including programmatic swaps and rapid selections.
- Restore split windows from diff mode when a live diff closes or moves to
  another buffer.
- Keep configured base-pane widths after resize, using the combined pane width
  for ratios and column counts for absolute values.
- Restore Markdown editor guards after transfers and release closed sessions
  without waiting for another buffer edit.
- Avoid retaining previous base contents in undo history or leaving extra
  scratch buffers behind during live-diff transfers.
- Reject hunk reverts during live-diff transfers to protect unsaved edits in the
  previous file.
- Restore a file's own window options and winbar when you return to it after a
  live-diff transfer, or when a transfer ends on an unsupported file.
- Restore Aerial symbol updates for outgoing files still visible in other
  splits.

## [0.11.0] - 2026-10-09

### Added

- Native per-file Compare snapshots preserve marks and jump history. Cache up to
  32 files by default; `compare.max_cached_files = 0` keeps all visited files.
- Add configurable `<leader>vf` (files), `<leader>ve` (edit), and `<leader>v?`
  (help) pane shortcuts, `compare_action()`, and matching Compare commands.
- Edit at the review cursor, mapping through saved and unsaved changes.

### Changed

- Single-key Compare actions apply only to the file list. Text panes retain
  ordinary Vim motions, search, macros, and selection.
- File and grep searches open editable files in the original editing window,
  preserving search positions and the current comparison.

### Fixed

- Protect snapshot reloads and stale snapshot names from filesystem reads.
- Preserve snapshot text and marks through reload failures, and keep the current
  snapshot cached while metadata is shown.
- Keep externally displayed snapshots intact when the comparison base changes.
- Match editing paths exactly. Close the last comparison tab safely and preserve
  unsaved buffers, including extra editing splits.

## [0.10.0] - 2026-10-08

### Added

- Cycle Compare files with `]b` and `[b`, including counts such as `3]b`.
  Revisiting restores both panes' review positions without adding editing
  buffers.
- Add `:LazyVCS compare next` and `prev`, Lua `compare_next(count)` and
  `compare_prev(count)`, and configurable file navigation keys.

### Fixed

- Open AstroNvim file and grep search results from Compare without `E1513`. Keep
  the diff panes and focus the selected saved line.
- Keep Compare actions such as `e` available in both panes after filetype
  changes. Explain when the file list already fits or cannot widen further.
- Preserve panes when opening directory or terminal buffers, and retain review
  positions after metadata-only visits.
- Clear pending focus requests when a comparison preview fails.
- Restore horizontal scrolling and keep reviewed lines visible inside folds.

## [0.9.0] - 2026-10-08

### Added

- Navigate Compare hunks with `]v` and `[v` from either pane or the file list.
- Review files with Enter or double-click, preview with `P`, and return with
  `Esc`. First activation focuses the first hunk; later activation preserves
  your position. Deleted files focus the base pane.
- Document `<leader>vc` and `<leader>vC` shortcuts for lazy.nvim and AstroNvim.

### Fixed

- Choose a comparison base from the editor even when a remembered base exists.
- Cancel stale preview focus requests after navigation, refresh, or closing.
- Keep deletion anchors and folded hunks visible when navigating.
- Remove vulnerable glob tooling from Markdown checks and update its math
  parser.

## [0.8.1] - 2026-10-01

### Fixed

- Use normal syntax colors in every diff pane, including LSP-inactive code. Set
  `diff_highlighting = "editor"` to retain semantic colors.
- Preserve other windows' colors and restore theme namespaces when diffs close.
- Update security-support versions and shorten documentation and comments.

## [0.8.0] - 2026-09-10

### Added

- Open repository comparisons with `C` or repository actions in source control.
- Blame visually selected lines in editor buffers and comparison text panes.

### Changed

- Comparison rows show filenames first, theme colors, and the previewed-file
  marker.
- In Compare, `e` fits the sidebar width and `o` edits the file.
- The sidebar mapping returns to source control; reopening refreshes the
  existing comparison and preserves your place.

### Fixed

- Keep saved-pane attribution pinned on older Git versions.
- Skip automatic SVN blame for new unsaved files without an SVN error.
- Preserve manual widths, selection, and preview positions across refreshes and
  resizing.
- Keep help and metadata separate from pending text previews.
- Avoid orphaned blank buffers and editing into plugin-owned windows.

## [0.7.1] - 2026-09-10

### Fixed

- Updated the Markdown tooling's TOML parser to fix GHSA-7w5x-hrqm-74c2.
- Dependency audits now include development tools.
- The confirmation UI test waits for repository discovery before checking cursor
  restoration, avoiding a timing race on slower runners.

## [0.7.0] - 2026-09-10

### Added

- Read-only total comparisons against a chosen Git base or SVN URL/revision,
  with remembered bases, saved untracked files, and explicit editing.
- Sidebar help and a scrollable job profile.

### Fixed

- Automatic blame skips ignored and untracked files without notifications.
- SVN blame maps saved and unsaved edits to the correct lines and handles `@`
  filenames. Git blame accepts SHA-256 commit IDs.
- Cancelled blame resolution can restart. Typed diff refresh preserves its
  sources.
- Incomplete command output is rejected before diffing or reverting.
- Missing comparison content no longer hides unrelated command failures.
- Repository probes share in-flight work and use a bounded cache. Wrapped diff
  alignment limits work and allocations to the visible viewports. Editor
  requests have reserved workers so sidebar commands cannot block them.
- Conflict comparisons handle missing index stages, including add/add and
  delete/modify conflicts. Automatic signs skip unmerged index entries. Git
  diagnostics use a stable locale.
- Signs defer to gitsigns before loading content and reuse unchanged renders.
- Blame and signs check both disk and buffer sizes.

### Maintenance

- Updated stable CI to Neovim 0.12.5 with verified release checksums.
- Shortened setup documentation and corrected signed-release instructions.

### Previously unreleased safety fixes

- Destructive actions confirm consistently and refuse to act when the buffer,
  cursor, or selected hunk changed while the confirmation was open.
- Whole-file discards always show their own confirmation, even when
  `confirm_mutations` is off or session prompts have been suppressed.
- Configuration and JSON writes handle partial writes without leaving a
  truncated file.
- The supported-version table in `SECURITY.md` matches the current release.

## [0.6.2] - 2026-09-03

Safety and maintenance release. Repository actions now protect unsaved buffer
changes without blocking operations that leave the worktree untouched.

### Fixed

- Worktree-changing Git and Subversion operations stop before overwriting a
  modified buffer in the target repository.
- The buffer guard resolves relative paths, repository symlinks, tracked
  symlinks, and external aliases that point back to tracked files.
- Push-only sync and creating a branch at the current `HEAD` remain available
  with modified buffers because neither operation rewrites the worktree.
- Mutation failures keep bounded output so a noisy process cannot grow memory
  without limit. Truncated streams retain their beginning and report omitted
  bytes.
- Safety cleanup tests use valid Lua types under strict language-server checks.

### Documentation

- Replaced the long README reference manual with a first-run guide and links to
  the complete built-in help.

### Internal

- Kept CodeQL setup and analysis actions on the same version and grouped their
  dependency updates.
- Updated the checkout action and hardened pull-request review automation.

## [0.6.1] - 2026-08-07

### Fixed

- Sidebar discovery runs asynchronously and shows a loading state. Unreachable
  SVN servers no longer freeze the editor during discovery.
- Refresh discovers repositories created or removed since the sidebar opened.
- Canonical root identities keep symlinked macOS paths in the same cache and
  session.
- Cancellation drains jobs queued by completion callbacks. Closing the sidebar
  also cancels branch enumeration and prevents late pickers.
- Aborting a buffer transfer leaves other windows' transfers running.
- Blame width uses terminal cells; byte truncation preserves UTF-8 characters.
- Executable probes rerun after PATH changes, including Homebrew configuration.
- `util.trim` returns only the string. Failed blame construction cleans up
  autocommands, blame splits reuse a namespace, and persistence failures warn
  once.

### Maintenance

- Corrected help commands and fixed sidebar mapping documentation.
- CI checks explicit diff ranges, including pull-request merge commits.
- Test fixtures ignore developer Git configuration. New specs live in sibling
  modules because the main spec reached LuaJIT's local-variable limit.

## [0.6.0] - 2026-08-05

### Added

- `base_window.align_wrapped = "auto"` pads wrapped diff lines to align their
  screen rows. The default is "off" because native scroll binding cannot see
  virtual padding. Padding changes no text and is skipped when another window
  shows the same buffer.
- `base_window.cursor_sync` defaults to true.

### Fixed

- Scroll events follow the focused pane when both move, except when wrapped
  alignment already relies on native binding.
- Reassert `scrollbind` and `cursorbind` after `diffthis`.
- Resizing and rebalancing resynchronize panes. Unrelated scroll events are
  ignored.
- Restore `smoothscroll` with the other window options on close.

## [0.5.0] - 2026-07-28

Hardening release. An exhaustive audit of the 0.4.x tree produced 32 confirmed
findings, tracked as #17-#24; this release fixes all of them, along with
independent findings from a follow-up architecture review. Every user-facing
command keeps working — the only breaking change is the `mutation_timeout_ms`
default described below.

### Changed

- **Breaking:** `source_control.background.mutation_timeout_ms` now defaults to
  `120000` instead of being unlimited, and `0` is rejected at setup. A mutation
  that hangs forever cannot be told apart from one still running, so it now
  always has a finite deadline. If you previously set it to `0`, choose a real
  timeout instead.
- Every source-control command now runs through one bounded, cancellable
  scheduler. Tasks carry an owner, scope, repository, generation, priority,
  timeout, and output limit; Git and SVN get separate worker pools
  (`background.git_workers`, `background.svn_workers`). Timeouts escalate
  `SIGTERM` to `SIGKILL` after a grace period, and a worker slot is held until
  the child process is actually reaped.
- Repository discovery, status hydration, branch switching, blame, and signs are
  asynchronous and cancellable. Synchronous subprocess calls have been removed
  from user-facing paths.
- Collapsed sidebar sections no longer build their children, and renders are
  coalesced and cached per revision, so large repositories stay responsive.
- `ai.commit_message.context` accepts `staged_first`, `staged`, `unstaged`,
  `all`, or `status`.
- Each live-diff keymap in `keymaps` may be `false` to leave the key unmapped.
  Empty strings are rejected, and binding two actions to the same key is a
  configuration error.
- Unknown or removed configuration keys are reported once at startup instead of
  being ignored silently.

### Added

- `:LazyVCS sidebar cancel [path]` and
  `require("lazyvcs").source_control_cancel(path?)` cancel in-flight work,
  returning the number of cancelled tasks. `X` in the sidebar cancels the
  repository under the cursor.
- `:LazyVCS profile` shows recent command timings from a bounded history ring
  (`background.history_limit`).
- `source_control.remote_error_notifications` (`summary`, `inline`, `notify`) is
  now implemented rather than inert.
- `SECURITY.md`, a documented vulnerability-reporting path, and
  `.github/allowed_signers` so release tags are SSH-signed and verifiable.
- CodeQL analysis for GitHub Actions, Markdown lint and local-link checking,
  `actionlint`, `shellcheck`, and an npm audit gate. CI and release now share
  one reusable exact-commit verification workflow covering Neovim 0.11.0,
  0.11.7, and 0.12.4 on Linux, 0.11.7 and 0.12.4 on Windows, and 0.12.4 on
  macOS, plus both container E2E suites.

### Fixed

- Diff sessions are created transactionally: overwritten mappings and window
  options are restored exactly, and only session-owned windows are reset. Global
  `diffoff!` is never used, so unrelated diff groups are left alone.
- Splits that LazyVCS opens for a comparison are now owned and closed by the
  session, instead of leaking duplicate sidebar windows.
- Cancelling or invalidating one repository no longer strands its siblings in a
  permanent loading state, and no longer cancels work belonging to a different
  sidebar or tab.
- Prompts, confirms, and the AI commit popup are owned by a single modal
  lifecycle, so `<Esc>`, `:q`, and external window closure all cancel the
  underlying task exactly once.
- AI diff context is passed over stdin or a private `0600` attachment that is
  deleted on completion, so it never appears in process arguments or task
  listings.
- SVN status parsing uses a real entity-aware XML parser covering every status
  class, replacing regex matching.
- Persisted state is written atomically through a versioned schema with a
  migration from the 0.4.x format.
- Test fixtures build `file://` URLs correctly on Windows. They previously
  produced `file://C:/...`, which Subversion parses with `C:` as the URL
  authority; because CI's Windows runner has no `svn`, those specs skipped and
  the breakage stayed invisible.

## [0.4.2] - 2026-07-25

### Changed

- Live diff now mirrors the editable window's `wrap`, `linebreak`, and
  `breakindent` settings to the read-only base window. Add `followwrap` to
  `diffopt` to preserve wrapping through native diff mode; LazyVCS does not
  mutate `diffopt`.
- Documented Neovim's visual-alignment caveat for corresponding diff lines that
  wrap to different screen heights.

## [0.4.1] - 2026-07-25

Bug-fix release. An exhaustive audit of the 0.4.0 tree produced 69 findings, 43
of which survived adversarial verification; this release fixes the ones that
break the editor or block the UI thread. The remainder are tracked in #17-#24.

### Fixed

- **Inline blame no longer probes the VCS on every cursor movement.**
  `blame.lua` re-implemented backend probing locally instead of dispatching
  through `backends`, bypassing the probe cache, so every `CursorMoved` spawned
  `git rev-parse` (and `svn info`) synchronously.
- **`:q` no longer aborts with E937.** `layout.close` deleted the base buffer
  from inside that buffer's own `BufWipeout` autocmd; the surrounding `pcall`
  catches a Lua error but not an `emsg`.
- **Closing the sidebar as the last window no longer wedges the toggle.**
  `nvim_win_close` raised E444 out of the `q` keymap and left the window id set.
- **The sidebar finds the repository when opened from a subdirectory.**
  Discovery only scanned downward, so `cd repo/src && nvim` found nothing.
- **Backend resolution handles directory arguments.** The probe cwd and cache
  key came from `vim.fs.dirname`, so a repo root was probed against its parent
  and reported "No Git or SVN working copy found" — reached whenever the current
  buffer is not a real file, e.g. `:LazyVCS files` from a no-name buffer.
- **Negative backend probes expire after 5s** instead of being cached for the
  session, so a directory that becomes a working copy (`git init`, a clone)
  starts showing signs and diffs without restarting Neovim.
- **Non-ASCII filenames work in `:LazyVCS files`.** `git status --porcelain`
  C-quotes such paths; the quotes were stripped but the backslash escapes were
  not decoded, and `vim.fs.normalize` then turned them into path separators. A
  file legitimately named `a -> b.txt` is also no longer truncated.
- **Buffer-transfer failures are reported.** The async callback dropped its
  error argument, so a real backend failure (git mid-rebase, an `index.lock`, a
  timed-out `svn cat`) tore the diff down silently.
- **No orphaned diff window** when the transfer's target window has since moved
  to a third buffer; the unreachable session is now closed.
- Removed the synchronous `is_versioned()` probe from the signs hot path, which
  ran on every `BufEnter`/`BufReadPost`/`TextChanged`.

### Changed

- `vim.validate` migrated to the current `(name, value, validator)` signature;
  the documented minimum is now **Neovim 0.11**.

### Added

- Windows CI job. CI was Ubuntu-only while the primary development platform is
  Windows, which hid 10 spec failures and a `util.relpath` nil return.
- Issue forms, PR template, CODEOWNERS, dependabot.

## [0.4.0] - 2026-07-24

### Changed

- **Breaking:** the 47 user commands are replaced by a single `:LazyVCS` command
  with two-level tab completion (`:LazyVCS diff open`, `:LazyVCS blame split`,
  `:LazyVCS hunk next`, ...). Bare `:LazyVCS` toggles the source-control
  sidebar. The `LazyVcs*` casing twins, `:VcsLiveDiffOpen`, and the `Svn*`
  svnsigns.nvim aliases are removed, along with the `compat.svnsigns_commands`
  option.
- All buffer operations now dispatch through the backend registry, so `files`,
  `preview`, `revert`, `signs refresh` and hunk revert work in Git repositories.
  They previously did nothing outside an SVN working copy.
- `use_gitsigns` (default true) now controls only whether Git gutter signs are
  delegated to gitsigns.nvim; lazyvcs renders them natively when it is absent.
- Removed the `source_control.ui = "neo-tree"` value. The Neo-tree adapter was
  already gone, so the option is now rejected instead of silently ignored.

### Added

- `backends/init.lua` exposes the full backend interface (`resolve`, `root`,
  `is_versioned`, `load_base`, `load_base_async`, `changed_files`,
  `revert_file`, `blame_lines`) and caches backend probing per directory,
  removing two subprocess spawns from every sign refresh.
- Git backend gained `root`, `is_versioned`, `load_base`, `load_base_async`,
  `changed_files` and `revert_file` to match the SVN backend.
- `stylua.toml` and `.gitattributes`, so formatting and line endings are
  identical on Windows and in CI.

### Fixed

- Buffer-transfer failures no longer hang interactive Neovim. `open_session`
  re-raised layout errors and `handle_pending_transfer` called it unprotected
  inside `vim.schedule`; headless Neovim only logs such an error, but
  interactive Neovim blocks on the hit-enter prompt.
- `util.system_result` bounds `proc:wait()`, which previously had no timeout and
  could freeze the UI thread indefinitely against an unreachable SVN server.
- Buffer transfers are fully asynchronous. Navigating to a tracked SVN file ran
  `svn info` and `svn cat` on the UI thread while the signs autocmd ran its own
  commands against the same working copy; contending on the SVN working-copy
  lock froze Neovim for ~60s until both synchronous calls timed out.
- Gutter and blame highlights are re-applied on `ColorScheme`. They are defined
  as `default = true` links, which `:colorscheme` clears, so every lazyvcs
  highlight silently reverted after a theme switch.
- Test fixtures normalize `vim.fn.tempname()`, fixing 10 spec failures on
  Windows caused by mixed `\` and `/` separators.
- SVN added files use an empty base consistently for signs, live diff, and
  inline blame. Inline blame renders added-file lines as uncommitted instead of
  surfacing `svn blame` errors while moving across buffers.

### Removed

- `lua/lazyvcs/svn_ui.lua`, a pass-through shim whose functions forwarded to
  `blame` and `signs`. Use `lazyvcs.buffer_ops` or the public `lazyvcs` API.

## [0.3.0] - 2026-05-31

### Changed

- Live diff now follows the universal old/new convention: the read-only VCS base
  (the old version) is shown in the **left** window and the editable file (your
  new changes) in the **right** window, matching git, VS Code, GitHub, and
  `vimdiff`. Previously the sides were reversed.
- Inline SVN blame follows the cursor instantly. Full-file blame is fetched once
  per buffer and cached, and the cursor-follow render no longer waits behind the
  fetch debounce, so the overlay no longer lags when moving up and down.
  `blame.delay_ms` now only debounces the initial fetch and defaults to `150`
  (was `500`).

### Added

- Inline blame is now a single global toggle that persists across sessions.
  `:LazyVcsBlame` enables or disables the overlay for every supported SVN
  buffer, and with the new `blame.persist` option (default `true`) the choice is
  saved to `stdpath("state")/lazyvcs/state.json` and restored on the next
  launch.

## [0.2.1] - 2026-05-17

### Fixed

- The asynchronous SVN cancellation test skips when SVN is unavailable and
  restores its mocked process launcher after assertion failures.

## [0.2.0] - 2026-05-17

### Added

- Native source-control sidebar for nested Git and SVN repositories without a
  Neo-tree dependency.
- SVN gutter signs, inline current-line blame, fixed-width blame split, line
  log, file picker, preview, and revert commands.
- Background source-control jobs so repo sync/update/commit/switch operations do
  not block the editor.
- VS Code-style branch picker, mutation confirmation popup, and AI-assisted
  commit-message generation through optional editor or CLI providers.
- Docker E2E coverage for vanilla Neovim and AstroNvim plus native sidebar UI
  tests.

### Changed

- Documentation now focuses on the standalone plugin install path for vanilla
  Neovim, lazy.nvim, and AstroNvim.
- Optional integrations are detected at runtime; users get vanilla behavior when
  dependencies are absent and enhanced behavior when they are already installed.

### Fixed

- Git-only setups continue to work when Subversion is not installed, including
  asynchronous command paths.
- Source-control rows preserve cached metadata during refresh and keep other
  repos usable while one repo is busy.

## [0.1.0] - 2026-05-16

First tagged release.

### Fixed

- Missing SVN no longer breaks Git workflows. Missing subprocess executables
  return a failure result instead of raising.
- Tests report individual failures and skips, continue through the suite, and
  return a failing exit status when needed. SVN fixtures skip without svnadmin.

### Added

- GitHub Actions for CI, tagged releases, and Docker AstroNvim E2E.
- Help-tag generation checks, a changelog, and the README CI badge.

[0.1.0]: https://github.com/Reddimus/lazyvcs.nvim/releases/tag/v0.1.0
[0.2.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.1.0...v0.2.0
[0.2.1]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.2.0...v0.2.1
[0.3.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.2.1...v0.3.0
[0.4.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.3.0...v0.4.0
[0.4.1]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.4.0...v0.4.1
[0.4.2]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.4.1...v0.4.2
[0.5.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.4.2...v0.5.0
[0.6.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.5.0...v0.6.0
[0.6.1]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.6.0...v0.6.1
[0.6.2]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.6.1...v0.6.2
[0.7.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.6.2...v0.7.0
[0.8.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.7.1...v0.8.0
[0.7.1]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.7.0...v0.7.1
[0.8.1]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.8.0...v0.8.1
[0.9.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.8.1...v0.9.0
[0.10.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.9.0...v0.10.0
[0.11.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.10.0...v0.11.0
[0.11.1]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.11.0...v0.11.1
[0.11.2]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.11.1...v0.11.2
[0.11.3]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.11.2...v0.11.3
[0.11.4]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.11.3...v0.11.4
[0.11.5]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.11.4...v0.11.5
[0.11.6]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.11.5...v0.11.6
[0.11.7]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.11.6...v0.11.7
[0.12.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.11.7...v0.12.0
[0.12.1]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.12.0...v0.12.1
[0.12.2]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.12.1...v0.12.2
[0.13.1]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.13.0...v0.13.1
[0.13.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.12.2...v0.13.0
[Unreleased]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.18.2...HEAD
[0.18.2]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.18.1...v0.18.2
[0.18.1]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.18.0...v0.18.1
[0.18.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.17.0...v0.18.0
[0.17.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.16.1...v0.17.0
[0.16.1]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.16.0...v0.16.1
[0.16.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.15.0...v0.16.0
[0.15.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.14.3...v0.15.0
[0.14.3]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.14.2...v0.14.3
[0.14.2]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.14.1...v0.14.2
[0.14.1]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.14.0...v0.14.1
[0.14.0]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.13.5...v0.14.0
[0.13.5]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.13.4...v0.13.5
[0.13.4]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.13.3...v0.13.4
[0.13.3]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.13.2...v0.13.3
[0.13.2]: https://github.com/Reddimus/lazyvcs.nvim/compare/v0.13.1...v0.13.2
