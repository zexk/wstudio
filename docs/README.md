# docs/

Design context that is worth keeping but too long to live in code
comments. Code comments explain the why of the trickiest or most
arbitrary steps in place; when the explanation is really a shared
convention or a design story spanning files, it belongs here and the
code keeps a one-line pointer.

- [editing-grammar.md](editing-grammar.md): the vim grammar every
  pattern editor shares (counts, operators, motions, visual mode,
  dot-repeat) and how each editor maps the char/word/line hierarchy.
- [arrangement-playback.md](arrangement-playback.md): how pattern and song
  playback share devices, and why arrangement clips own their content.
- [midi-2.md](midi-2.md): UMP input, resolution flow, platform support, and
  deliberate MIDI 2.0 capability boundaries.
- [undo-redo.md](undo-redo.md): snapshot boundaries, swap-based history,
  parameter-nudge coalescing, and the deliberately limited undo scope.
- [user-config-storage.md](user-config-storage.md): paths, atomic JSON writes,
  corrupt-file quarantine, and the boundary between drum tuning and audio.
- [lua-api.md](lua-api.md): the `wstudio.api` surface every `init.lua` scripts
  against - options, keymaps, user commands, autocmds, and the project
  functions, with their argument shapes and errors.
- [built-in-themes.md](built-in-themes.md): the bundled colorschemes, what each
  one is derived from, and the rule new ones follow.
- [ui-conventions.md](ui-conventions.md): TUI layout and chrome
  conventions (row budget, status row, prompt row, frame bracketing,
  icon fallback) plus the design decisions behind them.
- [plugins.md](plugins.md): CLAP and VST3 hosting, scanning, the Linux plugin
  sandbox, and audio and MIDI device selection.
- [gamepad.md](gamepad.md): playing scale degrees and chords from a gamepad.
- [gui-color-identity.md](gui-color-identity.md): the GUI's Patina palette,
  semantic color roles, and contrast floors.

Contributor tooling, kept here for the same reason:

- [tui-screenshots.md](tui-screenshots.md): rendering a real PNG of the running
  TUI, and why the private tmux socket is not optional.
- [gui-screenshots.md](gui-screenshots.md): the same for the GUI, on an
  isolated Xvfb display.

Top-level documents:
`README.md` (pitch, build, usage), `CONTRIBUTING.md`, `CHANGELOG.md`, and
`FORMAT.md` (the `.wsj` save format and versioning policy).
