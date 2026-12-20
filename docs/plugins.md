# External plugins and devices

wstudio hosts stereo CLAP instruments and effects using the
[CLAP 1.2 ABI](https://github.com/free-audio/clap). Discovery follows
`CLAP_PATH` and the platform paths required by the CLAP specification.

On Linux, plugins of both formats load in a separate process by default, so
one that crashes or hangs degrades to silence in its own slot rather than
taking the session with it. Set `wstudio.o.sandbox_plugins = false` to host
them in-process instead. Other platforms always host in-process.

```sh
wstudio clap-scan
```

List backend-native audio and live MIDI device IDs with `wstudio devices`.
Use those values for `wstudio.o.audio_output_device`,
`wstudio.o.audio_input_device`, and `wstudio.o.midi_input_device`.
Explicit playback devices fail with backend error instead of silently switching
to silent playback.

The instrument and effect pickers divide devices into `Internal` and
`External` sections. External CLAP plugins are scanned automatically from
the platform's canonical directories. Use `RESCAN` beside the `External`
section, or `:plugin-scan`, after installing a plugin while wstudio is open. Set
`wstudio.o.clap_plugin_path = "/path/to/clap"` in `init.lua` to scan only a
fixed custom directory instead.

wstudio also hosts VST3 instruments and effects. Discovery checks `VST3_PATH`
before standard Linux, Windows, and macOS VST3 directories. Set
`wstudio.o.vst3_plugin_path = "/path/to/vst3"` to scan one custom directory,
or inspect discovery with:

```sh
wstudio vst3-scan
```

VST3 supports one mono or stereo main output for instruments, and one mono or
stereo main input and output for effects. Notes, mapped MIDI CC and pitch bend,
transport, generic parameter editing, opaque component/controller state,
latency queries, restart notifications, and native editor windows are
supported. Multiple buses, sidechains, surround, and sample-accurate parameter
ramps are not supported.

The scan prints `<plugin-id> <name> <path>`. In either frontend, select a
track and use:

```text
:clap-instrument <plugin-id> <path>
:clap-fx <plugin-id> <path>
:clap-param <1-based-index> [plain-value]
```

CLAP audio, notes, MIDI, transport, parameters, opaque state, latency, tails,
logging, main-thread callbacks, parameter flushes, dirty-state notifications,
and native floating or host-windowed GUIs are supported. Use `:clap-gui` on a
CLAP instrument or focused effect to toggle its window. Plugin identity and
state are saved in the `.wsj` project. Surround buses, polyphonic modulation,
plugin-requested restarts, and plugin-requested thread pools are not supported
yet.

External controller input accepts MIDI 1.0 and MIDI 2.0 Universal MIDI Packets
through ALSA sequencer on Linux, CoreMIDI on macOS, and Windows MIDI Services.
Note velocity, CC,
pitch bend, pressure, and
per-note pitch bend retain MIDI 2.0 resolution through built-in synth routing;
program and bank changes reach hosted plugins. Windows falls back to MIDI 1.0
WinMM when Windows MIDI Services is unavailable.
Profiles, Property Exchange, SysEx, Flex Data, and Stream
messages are not advertised as supported. See [MIDI 2.0 input](docs/midi-2.md).

