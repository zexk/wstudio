# wstudio

A keyboard-driven DAW with vim modes, in [Zig](https://ziglang.org/) 0.16.
Runs as a native GUI or in the terminal.

![Night Ferry, the example song, in the arrangement view](docs/assets/arrangement.png)

Normal mode moves around the project and drives the transport, insert mode
plays the keyboard as a piano, visual mode selects ranges, and `:` runs
commands. Instruments and effects are built in (pianos, synths, samplers, a
drum machine, a slicer, 26 effects), and CLAP and VST3 plugins load
alongside them.

## Download

Rolling is a pre-release of `master` that updates after the full CI suite and
all five builds pass. The links stay the same, so run `wstudio --version`
to see the date, commit and project format of your copy.

| Platform | Download |
| --- | --- |
| Linux | [x86-64](https://github.com/zexk/wstudio/releases/download/rolling/wstudio-linux-x86_64.tar.gz) |
| Windows | [x86-64](https://github.com/zexk/wstudio/releases/download/rolling/wstudio-windows-x86_64.zip) · [Arm64](https://github.com/zexk/wstudio/releases/download/rolling/wstudio-windows-arm64.zip) |
| macOS | [Apple silicon](https://github.com/zexk/wstudio/releases/download/rolling/wstudio-macos-arm64.tar.gz) · [Intel](https://github.com/zexk/wstudio/releases/download/rolling/wstudio-macos-x86_64.tar.gz) |

Check the archive against [SHA256SUMS](https://github.com/zexk/wstudio/releases/download/rolling/SHA256SUMS)
and extract the whole folder. Open `wstudio`, `wstudio.exe` or `wstudio.app`.
For the terminal, run `./wstudio --tui demos/night-ferry.wsj` from that folder
(on Windows, `.\wstudio.exe --tui demos\night-ferry.wsj`).

Linux needs glibc 2.31 or newer, ALSA and libsndfile (`libasound2` and
`libsndfile1` on Debian 11 and Ubuntu 22.04). The GUI uses OpenGL with X11 or
Wayland. The Windows archives include their DLLs.

Back up your projects before updating. If a format changes, the last rolling
build for that format stays available as `format-<number>`. Use it to export
JSON, then import the JSON with the new build. See the [conversion
instructions](FORMAT.md#converting-across-a-bump).

## Build

```sh
nix develop                                   # zig and audio libraries
zig build run                                 # GUI, blank project
zig build run -- demos/night-ferry.wsj        # GUI, example song
zig build run -- --tui demos/night-ferry.wsj  # terminal UI
zig build run -- render demos/night-ferry.wsj night-ferry.wav
```

Without Nix, skip the first line. Install Zig 0.16, pkg-config and the
development files for libsndfile, SpeexDSP, Rubber Band 4 or newer and Lua 5.4
(`pkg-config --modversion lua` should report 5.4.x). On Linux, also install
ALSA headers 1.2.10 or newer. The GUI uses OpenGL and X11 or Wayland on
Linux. See [CONTRIBUTING.md](CONTRIBUTING.md).

`zig build` installs the program at `zig-out/bin/wstudio` on Linux and
macOS. Use `zig build --prefix ~/.local` for a per-user install. Keep
`wstudio-plugin-bridge` beside the executable and the acoustic library in
`share/wstudio/library` under the same prefix.

## Use

Press `Esc` to leave a mode or go back. Keys are case-sensitive. To run a
command, type the colon and the command, then press `Enter`.

| From Tracks | Action |
| --- | --- |
| `j` / `k` | move down / up |
| `Enter` | pick an instrument on a blank track or open the selected editor |
| `a` | add a blank track |
| `p` | open the piano roll or step grid, also from instrument controls |
| `i` | play notes on the `a` and `q` rows, with `z` / `x` to change octave |
| `f` | choose a synth preset, drum kit, acoustic bank or SoundFont preset |
| `-` / `+`, `<` / `>` | adjust track gain and pan |
| `s` | open the FX chain, then `a` to add an effect |
| `Tab` | switch between Tracks and Arrangement |
| `T` | switch between song and pattern playback |
| `Space` | start or stop playback |
| `u` / `U` | undo / redo |
| `?` or `:help` | show keys for the current view. Search with `/` and `Enter` |

For a beat, press `Enter`, choose **Drum Machine**, then choose **digital**
(`init` is empty). Press `p` for the grid, then `-` to shorten the loop to
one bar. Type `4n` four times on the kick row to place a hit every four
steps. Press `Space` to hear it. In the grid,
`i` lets you play pads live and records hits while the transport runs.
At octave 4, try `d`, `r` and `t` for pads 1, 3 and 5.

Use `:write song.wsj` to save and `:edit` to browse projects. Use `:quit`
to exit or `:write-quit` to save and exit.

`:bounce mix.wav` exports the current playback mode. For the whole song,
stop playback and press `Tab` from Tracks to open Arrangement in song mode.
Tabbing back while stopped selects pattern mode. An enabled A/B loop limits
the export to that range. Press `=` in Arrangement to toggle the loop.

[Night Ferry](demos/night-ferry.wsj) is a finished ten-track song to open
and take apart. [Shear Pin](demos/shear-pin.wsj) is a 174 BPM neurofunk
track. Compare the Auger synth with Swarf, which slices a recording of
the same patch.

[Curb Appeal](demos/curb-appeal.wsj) is a 95 BPM G-funk track built around
the slicer. At bar 37, Overlook turns a single sung note into chords. At
bar 45, Brass Rail plays a new solo from 16 cuts of a tenor sax recording.
The [sample credits](demos/curb-appeal.md) link to all seven CC0 sources.

[Fine Print](demos/fine-print.wsj) is a 90 BPM West Coast rap instrumental.
Solo Deed and Escrow to hear how the finger bass and mono synth share
the low end. The [track notes](demos/fine-print.md) trace the drum layers
and the typewriter that counts the band in.

[Paper Jam](demos/paper-jam.wsj) puts the same kit behind a two-bar bass
riff at 92 BPM. Play [Rush](demos/paper-jam-rush.wsj) to hear the five
instruments that went into the slicer. The [track notes](demos/paper-jam.md)
follow the first cut from the hook to the stuck key at bar 53.

## Configuration

`init.lua` in the [user configuration directory](docs/user-config-storage.md)
sets options, keymaps, `:` commands and autocmds, and can build a project
from code. If neither a user nor a system configuration exists, the first
launch writes a documented template (see [examples/init.lua](examples/init.lua)).
The API is in
[docs/lua-api.md](docs/lua-api.md). Nix users get `nixosModules.default` and
`homeManagerModules.default`:

```nix
programs.wstudio = {
  enable = true;
  settings.default_tempo = 128;
};
```

## Status

Rolling pre-release. Keep backups of `.wsj` projects while the
[format](FORMAT.md) settles.
Linux is used daily, Windows is tested by hand, and macOS only builds and
passes tests in CI. Reports from Mac users are welcome.

## Docs

- [docs/](docs/README.md): editing grammar, undo, UI conventions
- [docs/plugins.md](docs/plugins.md): CLAP, VST3, audio and MIDI devices
- [docs/gamepad.md](docs/gamepad.md): playing scales and chords on a controller
- [CHANGELOG.md](CHANGELOG.md), [FORMAT.md](FORMAT.md),
  [CONTRIBUTING.md](CONTRIBUTING.md)

## License

GPL-3.0-or-later, Copyright (c) 2026 zexk. See [LICENSE](LICENSE). Releases up
to and including v1.0.0-beta.9 were published under the MIT License and stay
available on those terms.

Bundled assets keep their own licenses: `src/assets/fonts/wstudio-icons.ttf` is
a subset of Symbols Nerd Font Mono (MIT, see `src/assets/fonts/LICENSE`),
DejaVu Sans is Bitstream's (see `src/assets/fonts/DEJAVU-LICENSE`), IBM Plex
Sans is IBM's (OFL-1.1, see `src/assets/fonts/PLEX-LICENSE`), and the
bundled acoustic sample library is public domain (CC0) from the VCSL,
FreePats and VSCO 2 CE projects (see `src/assets/library/README.md`).
