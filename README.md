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

Without Nix: Zig 0.16, libsndfile, speexdsp, Lua 5.4 and, on Linux, the ALSA
headers. See [CONTRIBUTING.md](CONTRIBUTING.md). The Linux release tarball
needs libsndfile installed (`libsndfile1` on Debian and Ubuntu); the Windows
archives bundle their DLLs.

## Use

| Key | Action |
| --- | --- |
| `enter` | on a blank track, pick an instrument; otherwise open its editor |
| `p` | the track's piano roll or step grid |
| `tab` | tracks to arrangement and back |
| `space` | play / pause |
| `i` | insert mode: the keyboard plays notes |
| `f` | presets for the selected track |
| `u` / `U` | undo / redo |
| `:help` | every key and command |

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
from code. The first run writes a documented template (see
[examples/init.lua](examples/init.lua)); the API is in
[docs/lua-api.md](docs/lua-api.md). Nix users get `nixosModules.default` and
`homeManagerModules.default`:

```nix
programs.wstudio = {
  enable = true;
  settings.default_tempo = 128;
};
```

## Status

Beta. Keep backups of `.wsj` projects while the [format](FORMAT.md) settles.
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
