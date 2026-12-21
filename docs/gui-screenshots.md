# GUI screenshots

Renders the actual GUI frontend to a PNG so widget bugs (misplaced hit
regions, overlapping text, a drag that doesn't update the value) are
visible, not just inferable from reading the ImGui call chain. Companion
to [tui-screenshots.md](tui-screenshots.md) for the TUI; same motivation,
different renderer.

The whole point is that it never touches the user's real X session. The
GUI runs on an isolated Xvfb display, screenshotted there, and torn down
- nothing appears on the physical desktop and nothing is left running.

## Tool

`tools/gui_screenshot.sh`, four subcommands:

```
tools/gui_screenshot.sh capture [project.wsj] OUTPUT.png   # one-shot
tools/gui_screenshot.sh start [project.wsj]                # granular:
tools/gui_screenshot.sh run -- <command...>                #   start once,
tools/gui_screenshot.sh shot OUTPUT.png                     #   then any
tools/gui_screenshot.sh stop                                #   number of run/shot round-trips
```

Use `capture` for a "does it render" check. Use the granular form to
click/drag/verify in a loop, e.g. testing a knob or the curve widget:

```
tools/gui_screenshot.sh start demos/night-ferry.wsj
tools/gui_screenshot.sh shot before.png
tools/gui_screenshot.sh run -- xdotool mousemove 400 300 click 1
tools/gui_screenshot.sh run -- xdotool mousemove 400 250 keydown 1 mousemove_relative -- 0 -50 keyup 1
tools/gui_screenshot.sh shot after.png
tools/gui_screenshot.sh stop
```

**Rebuild first.** `zig build test` does not reliably refresh
`zig-out/bin/wstudio` (see [tui-screenshots.md](tui-screenshots.md)) -
run plain `zig build` before a screenshot pass.

**Tools fetched ad hoc.** `xdotool` and `imagemagick` aren't in the
project devShell (X11 there is only for linking, not for driving a
display), so the script pulls them via `nix shell nixpkgs#xdotool
nixpkgs#imagemagick` on demand, same spirit as `tools/ansi2png.py`'s ad
hoc Pillow environment. `Xvfb` itself is expected to already be on
`$PATH` (it ships with the system X server package).

**Why an isolated display and not `:0`.** Driving the user's real X
session with `xdotool` would move their mouse, steal their keyboard
focus, and pop a visible window on top of whatever they're doing - the
GUI equivalent of running a screenshot pipeline on the default tmux
socket (see the TUI doc's private-socket rule). `gui_screenshot.sh`
picks the first free display number above 90 and starts its own `Xvfb`
there; every `xdotool`/`import` call in the script is scoped to that
`DISPLAY`, never the real one.

**Window detection.** `start` waits on `xdotool search --sync --name
"wstudio"` rather than a fixed sleep. The window is titled
`<project> - wstudio` (`syncWindowTitle` in `src/gui/gui.zig`, matching
the terminal title the TUI sets), so the match is on the suffix, not a
fixed name.

**Wayland leakage.** GLFW prefers Wayland over X11 if `WAYLAND_DISPLAY`
is set in the environment, and Xvfb only speaks X11 - the script unsets
it before launching wstudio so the X11 backend is always picked.

**Always the template config, never the real one.** `start` passes `-u
examples/init.lua` (see `docs/lua-api.md` and `cli: -u {path}`, stolen
from Neovim). Without it wstudio would load `~/.config/wstudio/init.lua`
- the user's own tuned `gui_font_size`, window size, or theme - and any
layout bug the screenshot pass finds could just be personal config, not
a real bug. The template is the fully-documented, all-defaults file
used to generate a missing user config, so it's the closest thing to
"what a fresh install looks like."

`start` also gives wstudio an isolated HOME, XDG config, and XDG state, and
copies any requested project there. User state and adjacent autosave backups
therefore cannot affect capture or modify source checkout.

**Screenshotting the root window**, not a specific window ID, is
deliberate: the virtual display only ever has the one wstudio window on
it (no window manager, no reparenting), so root capture is simpler and
more robust than tracking a window ID across `run` calls.

`shot` waits one second before capture because X window creation happens before
first buffer swap. Without that wait, one-shot capture can record Xvfb's black
root while wstudio is about to draw normally.

## State and cleanup

Each session has a name and a directory of its own under
`/tmp/wstudio-gui-shot-<uid>/<name>/`: the display number and both PIDs
(`state.env`), the isolated HOME, and the Xvfb and app logs
(`xvfb.log`, `app.log`) for debugging a failed `start`. Several sessions
can run at once, so two agents capturing in the same checkout never stop
each other's app.

`start` makes up a name and prints `export WSTUDIO_GUI_SHOT=<name>`; set
`WSTUDIO_GUI_SHOT` before `start` to choose the name instead. `run`,
`shot` and `stop` act on the session that variable names, and may leave it
unset only while exactly one session is running: with two, they refuse
rather than guess. `capture` uses a session of its own. `stop` kills both
processes and removes the session directory, including any autosave made
during capture. A session whose Xvfb has died is cleared the next time the
script looks.

## Reading the render

Same caveats as the TUI pipeline: this is a fresh install with no user
config, so themes/fonts are defaults, not the user's actual setup.
