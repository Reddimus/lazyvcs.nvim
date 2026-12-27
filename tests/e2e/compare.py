"""Exercise Compare in a real terminal, using the installed Neovim config."""

import json
import os
import pathlib
import sys
import time

import pexpect

import pty_input
from lua_literal import quote


artifacts = pathlib.Path(sys.argv[1]).resolve()
artifacts.mkdir(parents=True, exist_ok=True)
env = os.environ.copy()
env["TERM"] = "xterm-256color"
ready = artifacts / "startup-ready"
ready.unlink(missing_ok=True)
env["LAZYVCS_E2E_READY"] = str(ready.resolve())
init_file = os.environ.get("LAZYVCS_E2E_NVIM_INIT")
startup = [
    *(["-u", init_file] if init_file else []),
    "--cmd",
    "lua vim.api.nvim_create_autocmd('VimEnter',{once=true,callback=function() vim.fn.writefile({'ready'},vim.env.LAZYVCS_E2E_READY) end})",
]
child = pexpect.spawn("nvim", startup, env=env, dimensions=(40, 160), encoding="utf-8", timeout=40)
sequence = 0
deleted_name = "gone-" + "x" * 70 + ".txt"


def pause(seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            child.read_nonblocking(65536, timeout=0.05)
        except pexpect.TIMEOUT:
            pass


def ex(command):
    # macOS PTY queues are small: a long command line can fill the output queue
    # with redraws while its input is still being written.
    pty_input.send(child, ":" + command + "\r")


def snapshot():
    global sequence
    sequence += 1
    path = artifacts / f"compare-state-{sequence}.json"
    path.unlink(missing_ok=True)
    ex(
        "lua local c=require('lazyvcs.compare'); "
        "assert(vim.wait(15000,function() local s=c.current(); return s and s.preview_result end,10)); "
        "local s=c.current(); local w=vim.api.nvim_get_current_win(); "
        "local p=vim.api.nvim_win_get_position(s.sidewin); "
        "vim.fn.writefile({vim.json.encode({list=w==s.sidewin,saved=w==s.rightwin,"
        "base=w==s.leftwin,line=vim.api.nvim_win_get_cursor(w)[1],"
        "right=vim.api.nvim_win_get_cursor(s.rightwin)[1],"
        "left=vim.api.nvim_win_get_cursor(s.leftwin)[1],"
        "row=p[1]+s.row_by_path['sample.txt']+1,col=p[2]+6,"
        "text=vim.api.nvim_buf_get_lines(s.right,0,-1,false),"
        "path=s.shown_item.relpath,listed=#vim.fn.getbufinfo({buflisted=1}),"
        "width=vim.api.nvim_win_get_width(s.sidewin),auto=s.auto_width==true,"
        "picker=package.loaded['snacks']~=nil,"
        "readonly=not vim.bo[s.left].modifiable,editable=vim.bo[s.right].modifiable,"
        "real=vim.bo[s.right].buftype=='',snapshot_mode=not s.editable})},"
        + quote(path) + ")"
    )
    deadline = time.monotonic() + 25
    while time.monotonic() < deadline:
        if path.exists() and path.stat().st_size:
            return json.loads(path.read_text())
        # Drain terminal output so a full PTY cannot block rendering.
        try:
            child.read_nonblocking(65536, timeout=0.05)
        except pexpect.TIMEOUT:
            pass
    raise AssertionError(f"missing {path}")


def check_invariants(vcs):
    global sequence
    sequence += 1
    path = artifacts / f"compare-invariants-{sequence}.json"
    path.unlink(missing_ok=True)
    ex(
        "lua local ok,value=pcall(function() "
        "return {listed=fixture.listed==#vim.fn.getbufinfo({buflisted=1}),"
        "diff=fixture.before==require('helpers').exec({" + json.dumps(vcs) + ",'diff'},fixture.root)} end); "
        "vim.fn.writefile({vim.json.encode({ok=ok,value=value})}," + quote(path) + ")"
    )
    deadline = time.monotonic() + 25
    while time.monotonic() < deadline:
        if path.exists() and path.stat().st_size:
            result = json.loads(path.read_text())
            assert result["ok"], f"Compare invariant query failed: {result}"
            assert result["value"]["listed"], f"Compare listed-buffer invariant failed: {result}"
            assert result["value"]["diff"], f"Compare repository-diff invariant failed: {result}"
            return
        pause(0.05)
    raise AssertionError(f"missing Compare invariant response: {path}")


def expect_focus(kind, line=None):
    state = snapshot()
    assert state[kind], state
    if line is not None:
        assert state["line"] == line, state
    assert state["readonly"], state
    if state["path"] == "sample.txt":
        assert state["editable"] == (not state["snapshot_mode"]), state
        assert state["real"] == (not state["snapshot_mode"]), state
    return state


def assert_editor(name, line, *, window, timeout=5.0):
    path = artifacts / "editor-state.json"
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        path.unlink(missing_ok=True)
        # A picker can briefly show the selected file in the review pane
        # before Compare restores it and opens the file in the editor.
        ex(
            "lua local s=review_session; vim.fn.writefile({vim.json.encode({"
            "win=vim.api.nvim_get_current_win(),editor=s.origin_edit_win,review=s.rightwin,"
            "restored=vim.api.nvim_win_get_buf(s.rightwin)==s.right,"
            "name=vim.api.nvim_buf_get_name(0),line=vim.api.nvim_win_get_cursor(0)[1],"
            "editable=vim.bo.modifiable and vim.bo.buftype==''})}," + quote(path) + ")"
        )
        wait_deadline = min(deadline, time.monotonic() + 1.0)
        while not path.exists() and time.monotonic() < wait_deadline:
            pause(0.05)
        if path.exists() and path.stat().st_size:
            state = json.loads(path.read_text())
            last = state
            if (
                state["win"] == state[window]
                and state["restored"]
                and state["name"].endswith("/" + name)
                and state["line"] == line
                and state["editable"]
            ):
                return state
        pause(0.1)
    raise AssertionError(f"expected {name}:{line} in {window}, got {last}")


with (artifacts / "compare-terminal.log").open("w") as transcript:
    child.logfile = transcript
    try:
        # Drain startup output before sending a long Ex command. macOS PTYs
        # may still be canonical until Neovim has attached its terminal UI.
        deadline = time.monotonic() + 30
        while not ready.exists():
            if time.monotonic() >= deadline:
                raise AssertionError("Neovim did not finish terminal startup")
            try:
                child.read_nonblocking(65536, timeout=0.05)
            except pexpect.TIMEOUT:
                pass
        # Configure only the test fixture and base input. Feature actions below
        # use keyboard or terminal mouse events, never their Lua callbacks.
        ex("set mouse=a mousetime=500 nomore")
        for vcs in ("git", "svn"):
            setup = " ".join([
                "local root=vim.env.LAZYVCS_E2E_PLUGIN_ROOT or '/work/lazyvcs.nvim';",
                "package.path=root .. '/tests/?.lua;' .. package.path;",
                "local h=require('helpers');",
                "fixture=h.make_" + vcs + "_fixture(); local lines={};",
                "fixture.deleted=" + json.dumps(deleted_name) + ";",
                "for i=1,60 do lines[i]='line ' .. i end;",
                "h.write_file(fixture.file,table.concat(lines,'\\n') .. '\\n');",
                "for _,name in ipairs({'second.txt','third.txt',fixture.deleted}) do h.write_file(fixture.root .. '/' .. name,table.concat(lines,'\\n') .. '\\n') end;",
                "h.exec({'git','add','.'},fixture.root); h.exec({'git','commit','-m','e2e base'},fixture.root);"
                if vcs == "git" else "h.exec({'svn','add','second.txt','third.txt',fixture.deleted},fixture.root); h.exec({'svn','commit','-m','e2e base'},fixture.root); h.exec({'svn','update'},fixture.root);",
                "lines[8],lines[30],lines[50]='changed eight','changed thirty','changed fifty';",
                "h.write_file(fixture.file,table.concat(lines,'\\n') .. '\\n');",
                "for _,name in ipairs({'second.txt','third.txt'}) do h.write_file(fixture.root .. '/' .. name,table.concat(lines,'\\n') .. '\\n') end;",
                "h.exec({'" + vcs + "','rm',fixture.deleted},fixture.root);",
                "fixture.before=h.exec({'" + vcs + "','diff'},fixture.root);",
                "vim.ui.input=function(_,cb) cb(" + ("'HEAD'" if vcs == "git" else "h.file_url(fixture.repo) .. '@2'") + ") end;",
                "vim.cmd.edit(vim.fn.fnameescape(fixture.file));",
                "fixture.listed=#vim.fn.getbufinfo({buflisted=1});",
            ])
            ex("lua " + setup)
            child.send(" vc")
            expect_focus("list")
            ex("lua local s=require('lazyvcs.compare').current(); vim.api.nvim_win_set_cursor(s.sidewin,{s.row_by_path['sample.txt'],0})")
            child.send("P")
            state = expect_focus("list")
            assert state["text"][7] == "changed eight", state
            # SGR mouse coordinates are one-based and include the winbar.
            mouse = f"\x1b[<0;{state['col']};{state['row']}M"
            release = f"\x1b[<0;{state['col']};{state['row']}m"
            child.send(mouse + release)
            expect_focus("list")
            # State capture can take longer than 'mousetime' on a busy host.
            # Finish the single-click check, then send an actual double click
            # as one terminal write rather than timing it across an Ex query.
            pause(0.6)
            child.send(mouse + release + mouse + release)
            reviewed = expect_focus("saved", 8)
            child.send("e")
            assert expect_focus("saved", 8)["width"] == reviewed["width"]
            child.send("b")
            expect_focus("saved", 8)
            ex("LazyVCS compare width")
            widened = expect_focus("saved", 8)
            assert widened["auto"] and widened["width"] > reviewed["width"], widened
            ex("LazyVCS compare width")
            assert expect_focus("saved", 8)["width"] == reviewed["width"]
            for keys, line in (("]v", 30), ("]v", 50), ("]v", 8), ("[v", 50)):
                child.send(keys)
                expect_focus("saved", line)
            child.send(" vf")
            expect_focus("list")
            child.send("\r")
            expect_focus("saved", 50)
            child.send("\x17h")
            base = expect_focus("base", 50)
            ex("LazyVCS compare width")
            assert expect_focus("base", 50)["width"] > base["width"]
            ex("LazyVCS compare width")
            assert expect_focus("base", 50)["width"] == base["width"]
            child.send("]v")
            expect_focus("base", 8)
            ex("LazyVCS compare metadata")
            snapshot()
            ex("LazyVCS compare metadata")
            expect_focus("base", 8)
            child.send(" vC")
            expect_focus("base", 8)
            child.send("\x17l")
            expect_focus("saved", 8)
            child.send("]v")
            expect_focus("saved", 30)
            for keys, path, line in (("]b", "second.txt", 8), ("[b", "sample.txt", 30), ("2]b", "third.txt", 8)):
                child.send(keys)
                state = expect_focus("saved", line)
                assert state["path"] == path, state
            # A clean SVN root has no property row: Compare drops SVN's summary-only record.
            child.send("]b")
            state = expect_focus("base", 1)
            assert state["path"] == deleted_name, state
            child.send("]b")
            state = expect_focus("base", 30)
            assert state["path"] == "sample.txt", state
            child.send(" vf/third.txt\r")
            expect_focus("list")
            child.send("\r")
            expect_focus("saved", 8)
            ex("LazyVCS compare width")
            assert expect_focus("saved", 8)["auto"]
            ex("LazyVCS compare width")
            assert not expect_focus("saved", 8)["auto"]
            check_invariants(vcs)
            if state["picker"]:
                picker_probe = artifacts / "picker-state.json"

                def stop_picker_watch():
                    ex("lua if _e2e_pt then pcall(function() _e2e_pt:stop() _e2e_pt:close() end); _e2e_pt=nil end")

                def start_picker_watch():
                    stop_picker_watch()
                    picker_probe.unlink(missing_ok=True)
                    ex(
                        "lua _e2e_pt=vim.uv.new_timer(); _e2e_pt:start(0,30,vim.schedule_wrap(function() "
                        "pcall(function() "
                        "local pok,p=pcall(function() return package.loaded.snacks and Snacks.picker.get()[1] or nil end); "
                        "if not pok then p=nil end; "
                        "local inp=nil; local sel=''; "
                        "for _,w in ipairs(vim.api.nvim_list_wins()) do "
                        "local b=vim.api.nvim_win_get_buf(w); local ft=vim.bo[b].filetype; "
                        "if ft=='snacks_picker_input' then inp=vim.api.nvim_buf_get_lines(b,0,1,false)[1] or '' "
                        "elseif ft=='snacks_picker_list' then "
                        "local c=vim.api.nvim_win_get_cursor(w)[1]; "
                        "sel=vim.api.nvim_buf_get_lines(b,math.max(0,c-1),c,false)[1] or '' "
                        "end end; "
                        "local cok,cur=pcall(function() return p and p:current() end); "
                        "if cok and cur and cur.file then sel=cur.file .. ' ' .. sel end; "
                        "local cntok,cval=pcall(function() return p and p:count() or 0 end); "
                        "pcall(vim.fn.writefile,{vim.json.encode({open=inp~=nil,input=inp or '',mode=vim.api.nvim_get_mode().mode,selected=sel,count=cntok and cval or 0})},"
                        + quote(picker_probe)
                        + ") end) end))"
                    )

                def wait_picker(predicate, timeout=15.0):
                    watch_deadline = time.monotonic() + timeout
                    last = None
                    while time.monotonic() < watch_deadline:
                        if picker_probe.exists() and picker_probe.stat().st_size:
                            try:
                                last = json.loads(picker_probe.read_text())
                                if predicate(last):
                                    return last
                            except json.JSONDecodeError:
                                pass
                        pause(0.03)
                    raise AssertionError(f"timed out waiting for picker state: {last}")

                ex("lua vim.cmd('silent cd ' .. vim.fn.fnameescape(fixture.root))")
                snapshot()
                ex("lua review_session=require('lazyvcs.compare').current()")
                start_picker_watch()
                child.send(" ff")
                wait_picker(lambda s: s.get("open") and s.get("mode", "").startswith("i"))
                child.send("second.txt")
                wait_picker(
                    lambda s: s.get("open")
                    and "second.txt" in s.get("input", "")
                    and "second.txt" in s.get("selected", "")
                )
                child.send("\r")
                assert_editor("second.txt", 1, window="editor")
                stop_picker_watch()
                ex("lua vim.api.nvim_set_current_win(review_session.rightwin)")
                picked = expect_focus("saved", 8)
                assert picked["path"] == "third.txt", picked
                start_picker_watch()
                ex("lua Snacks.picker.grep({cwd=fixture.root,search='changed thirty',glob='third.txt'})")
                wait_picker(lambda s: s.get("open") and s.get("count", 0) > 0 and "third.txt" in s.get("selected", ""))
                child.send("\r")
                assert_editor("third.txt", 30, window="review")
                stop_picker_watch()
                # The selected path is already the real right-hand buffer.
                # Native picker jumps update its position without replacing it.
                expect_focus("saved", 30)
            ex("LazyVCS compare close")
            ex("lua require('helpers').cleanup()")
        ex("qa!")
        child.expect(pexpect.EOF)
        child.close()
        assert child.exitstatus == 0 and child.signalstatus is None, "Neovim terminal child failed"
    finally:
        if child.isalive():
            child.send("\x1b:qa!\r")
        child.close(force=True)

print("Compare terminal E2E passed for Git and SVN")
