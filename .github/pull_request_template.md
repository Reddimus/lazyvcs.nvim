## What and why

<!-- Describe the change and the problem it fixes. -->

## Verification

<!-- Summarize checks run and any platform scope. -->

- [ ] `stylua --check lua plugin tests`
- [ ] `lua-language-server --check=. --check_format=pretty --checklevel=Warning`
- [ ] `LAZYVCS_REQUIRE_SVN=1 nvim --headless -u NONE -l tests/run.lua`
- [ ] `bash tests/minitest.sh`
- [ ] `nvim --headless -u NONE -l tests/native_smoke.lua`
- [ ] Markdown checks (`npm run format:md:check`, `npm run lint:md`,
      `npm run lint:links`)

## Invariants

Confirm the change adheres to `CONTRIBUTING.md`:

- [ ] No synchronous VCS call on navigation, autocmd, or keystroke paths
- [ ] Async/scheduled/autocmd callbacks wrap errors cleanly
      (`util.safe_callback`)
- [ ] VCS operations go through `lazyvcs.backends`
- [ ] Paths normalized carefully (`normalize_literal_path` / `relpath` /
      `svn_target`)
- [ ] Highlights link to standard groups (`default = true`) with no hardcoded
      colors
