# Contributing

## Requirements

- Neovim 0.11+ (CI tests 0.11.0, 0.12.7, and 0.13.0 on Linux; 0.11.7 and 0.13.0
  on Windows; 0.13.0 on macOS)
- `git` (2.31+), and `svn` (`svn` + `svnadmin`) so Subversion tests run instead
  of skipping
- [StyLua](https://github.com/JohnnyMorganz/StyLua) 2.5.2 and
  [lua-language-server](https://github.com/LuaLS/lua-language-server) 3.18.2
- Node 22+ (`npm ci`) for Markdown checks and workflow scripts
- `actionlint`, [zizmor](https://docs.zizmor.sh/) 1.31.1, `shellcheck`, and
  Python 3
- Docker, only for the Linux container E2E suites

## Running the checks

CI runs all gates in `.github/workflows/verify.yml`. Run them locally before
opening a pull request:

```sh
npm ci
npm run format:md:check                       # Markdown formatting
npm run lint:md                               # markdownlint
npm run lint:links                            # local Markdown links & images
npm run audit                                 # npm dependency audit
stylua --check lua plugin tests               # Lua formatting
VIMRUNTIME="$(nvim --headless --clean -c 'lua io.write(vim.env.VIMRUNTIME)' -c 'qa!')"
export VIMRUNTIME
lua-language-server --check=. --check_format=pretty --checklevel=Warning
node --test .github/scripts/review-fallback.test.cjs
actionlint                                    # workflow lint
zizmor --offline --format plain .github       # workflow security audit
SHELLCHECK_OPTS=--external-sources shellcheck tests/minitest.sh tests/ci/*.sh tests/e2e/*.sh
python3 -m py_compile tests/e2e/*.py tests/fixtures/*.py
python3 -m unittest discover -s tests/e2e -p 'test_*.py'
for script in tests/minitest.sh tests/ci/*.sh tests/e2e/*.sh; do bash -n "$script" || exit "$?"; done

nvim --headless -u NONE -l tests/native_smoke.lua   # startup smoke
LAZYVCS_REQUIRE_SVN=1 nvim --headless -u NONE -l tests/run.lua
tests/minitest.sh                                   # sidebar & UI tests
nvim --headless -u NONE -c 'helptags doc' -c 'quitall'
nvim --headless -u NONE -c 'set rtp+=.' -c 'runtime plugin/lazyvcs.lua' \
  -c 'checkhealth lazyvcs' -c 'quitall'
```

Exporting `VIMRUNTIME` is required for LuaLS because `.luarc.json` loads
`$VIMRUNTIME/lua` and promotes unused locals, unused functions, and unreachable
code to warnings (prefix intentionally unused identifiers with `_`).

On Windows, clone `mini.nvim` at the commit pinned in `tests/minitest.sh`, set
`MINI_TEST_PATH`, and run `nvim --headless -u NONE -l tests/minitest.lua`. Pass
explicit script paths to `shellcheck` in PowerShell. Container E2E checks can be
run locally with `tests/e2e/ubuntu-native.sh` and
`tests/e2e/ubuntu-astronvim.sh`. Set `LAZYVCS_REQUIRE_SVN=1` when verifying with
Subversion installed so missing SVN tools fail loudly instead of skipping.

To reproduce either macOS test job, run the headless `tests/run.lua` command
above with `LAZYVCS_TEST_PART=svn` for the SVN group or
`LAZYVCS_TEST_PART=general` for the other four groups. Leave it unset for the
full suite. To run one test, set `LAZYVCS_TEST_GROUP` and `LAZYVCS_TEST_CASE` to
its group and full name.

## Conventions

- **Formatting & line endings:** Use `stylua.toml` (`stylua lua plugin tests`)
  and Prettier (`npm run format:md`); `.gitattributes` enforces LF everywhere.
- **Non-blocking UI thread:** Navigation, autocmds, and keymaps must stay
  asynchronous (`load_base_async`, `blame_lines_async`). Synchronous VCS calls
  belong only in `health.lua`, editor-exit cleanup (`100 ms` TERM / `200 ms`
  KILL deadlines), and test helpers.
- **Safe async & autocmd callbacks:** Wrap scheduled/libuv callbacks with
  `util.safe_callback` or `pcall`; surface failures via single-line
  `util.notify`.
- **Backend facade:** Always go through `lazyvcs.backends` rather than importing
  `backends.git` or `backends.svn` directly. A new backend operation goes in the
  `lazyvcs.Backend` contract (`backends/types.lua`), which
  `tests/spec_backend_contract.lua` checks against both backends.
- **Highlighting & window options:** Link highlights with `default = true` and
  refresh on `ColorScheme` (never hardcode colors). Use local-scope helpers in
  `lazyvcs.util` when saving/restoring window options, and call
  `util.show_win_buffer` to detach diff mode cleanly before swapping buffers.
- **Literal path safety & child env:** Use `util.normalize_literal_path`,
  `util.relative_literal_path`, `util.relpath`, and `util.svn_target` (for SVN
  URL/path arguments that support `@PEGREV`; local `WCPATH` arguments use
  literal paths after `--`). Expand user input only at command boundaries
  (`command_path.lua`). Child Git commands strip `GIT_INDEX_FILE`,
  `GIT_OBJECT_DIRECTORY`, and related selector env vars, keeping
  `GIT_DIR`/`GIT_WORK_TREE` only inside validated work trees.
- **One top-level command:** Add user actions under `:LazyVCS` in
  `lua/lazyvcs/commands.lua`, and sync help docs + `:helptags doc`.
- **File size:** Keep each runtime file under 1,000 lines; split a module before
  it grows past that. `tests/spec_repository_audit.lua` checks this.
- **Tests:** Add regression cases to a focused `tests/spec_*.lua` module (the
  runner loads every one) as
  `h.case("test_<group>_<what>", function() ... end)`. Restore stubs with
  `h.stub`/`h.defer` so they come back even when a case fails, wait on
  conditions (`ctx.wait_for`, `h.await`) instead of fixed sleeps, and build
  fixtures with the `tests/helpers.lua` helpers.

## Writing PRs, docs, and comments

- Keep GitHub pull requests, documents, and comments clear, easy to follow, and
  as short as reasonably possible without sacrificing quality.
- Write for a contributor, reviewer, or user reading the material for the first
  time.
- Include videos, GIFs, images, or Mermaid diagrams whenever they serve as
  helpful visual aids.
- Omit context that is only local to you unless it is relevant to the writing.

## Architecture

```mermaid
flowchart TD
  accTitle: Module layout
  accDescr: Startup registers the LazyVCS commands, which open the UI. The sidebar, live diff, Compare, patch, and blame modules all reach Git and SVN through the backend facade, which runs processes through the process, util, and file_io modules. The UI also loads optional integrations.
  Boot["bootstrap.lua Startup"] --> Cmd[":LazyVCS Commands"]
  Cmd --> UI["UI & Sessions"]
  UI --> SC["source_control/* Sidebar & Ops"]
  UI --> Live["actions.lua / layout.lua Live Diff"]
  UI --> Cmp["compare*.lua Total Review"]
  UI --> Pat["patch.lua Patch View"]
  UI --> BS["blame.lua / signs.lua Inline & Splits"]
  SC --> Backends["backends/* Git & SVN Facade"]
  Live --> Backends
  Cmp --> Backends
  Pat --> Backends
  BS --> Backends
  Backends --> Proc["process_*.lua / util.lua / file_io.lua"]
  UI --> Opt["integrations/* Optional Plugins"]
```

```mermaid
stateDiagram-v2
  accTitle: Sidebar repository lifecycle
  accDescr: Opening or refreshing the sidebar discovers repositories, loads each one's summary and status, and makes it active. Stage, unstage, commit, switch, and sync run as mutations; after preflight checks and the process settle, the repository and its panes refresh and it is active again. Closing runs cleanup with deadlines.
  [*] --> Discovering: Open / Refresh
  Discovering --> Hydrating: Repo roots found
  Hydrating --> Active: Summary & status loaded
  Active --> Mutating: Stage / Unstage / Commit / Switch / Sync
  Mutating --> Revalidating: Preflight checks & process settle
  Revalidating --> Active: Refresh repo & active panes
  Active --> [*]: Close / Cleanup deadlines
```

| Area                                                    | Responsibility                                                                         |
| ------------------------------------------------------- | -------------------------------------------------------------------------------------- |
| `bootstrap.lua`                                         | Startup hooks; each loads its feature on first use                                     |
| `commands.lua`, `config.lua`, `health.lua`              | `:LazyVCS` entrypoints, defaults validation, health checks                             |
| `source_control/*`                                      | Native sidebar tree, jobs queue, mutations, branch switch, AI commit messages          |
| `compare*.lua`, `absent_rail.lua`                       | Multi-file Compare review tabs, editable worktrees, collapsed rails, navigation        |
| `actions.lua`, `live_*.lua`, `layout*.lua`, `state.lua` | Per-file editable live diff, scroll/wrap alignment                                     |
| `highlighting*.lua`                                     | Highlight groups and pools                                                             |
| `blame*.lua`, `signs*.lua`, `diff_work.lua`             | Inline/split blame, visual selection blame, native/gitsigns gutter & hunk revert       |
| `patch*.lua`, `backends/patch*.lua`                     | Full working-tree patch generation, hunk navigation, bounded file I/O                  |
| `backends/*`                                            | Git and SVN backends behind one contract (`backends/types.lua`), XML/status parsers    |
| `process_*.lua`, `windows_process*.lua`                 | Child process options, spawning, cancellation, Windows job control                     |
| `integrations/*`                                        | Optional integration adapters (`gitsigns`, `snacks`, `fzf-lua`, `aerial`, `resession`) |

## Releasing

1. Move `## [Unreleased]` changes under `## [x.y.z] - YYYY-MM-DD` in
   `CHANGELOG.md` and update reference links at the bottom of the file. For a
   new minor, update `SECURITY.md`.
2. Confirm CI passes on `main`.
3. Create and push an SSH-signed annotated tag using a key trusted by
   `.github/allowed_signers`:

```sh
git -c gpg.format=ssh tag -s vx.y.z -m "Release vx.y.z"
git -c gpg.ssh.allowedSignersFile=.github/allowed_signers verify-tag vx.y.z
git push origin vx.y.z
```

`.github/workflows/release.yml` re-verifies the release commit, extracts the
matching `CHANGELOG.md` section, and publishes the GitHub release. Check both
install examples in fresh profiles. Confirm the loaded commit matches the tag,
then stage and unstage a hunk in a throwaway Git checkout.
