# .wsj project format

A `.wsj` file is a container holding two sections: the audio cache (every
user-loaded sample the project uses) and a compressed binary `Snapshot` of
the session (tracks, racks/instruments, arrangement, master FX) plus a
`version` field. One file, nothing beside it. The authoritative type
definitions live in `src/persist/types.zig` and the encoding in
`src/persist/bin.zig`; this doc is the human-readable map of that file, not
a replacement for it.

## Container layout

```
offset 0    "WSJ1"                4-byte magic
offset 4    u64 little-endian     offset of the snapshot section
offset 12   audio cache           sample blobs, concatenated
snap_offset .. EOF                the Snapshot, encoded then deflated
```

The blobs carry no headers of their own. `Snapshot.audio_cache` is the
directory: one `{ name, offset, len }` per blob, with absolute file offsets,
so loading slices sample bytes straight out of the file buffer it already
read. A project holding no user audio has an empty cache and a `snap_offset`
of exactly 12.

Offsets are validated on load: an entry reaching before the header or past
the start of the snapshot is treated as missing rather than trusted. See
[Audio cache](#audio-cache) below for what goes in it.

## Snapshot encoding

`src/persist/bin.zig` walks the snapshot types by comptime reflection and
writes them positionally:

```
bool        one byte, 0 or 1
int         LEB128, signed for signed types
float       raw IEEE bits, little-endian, 4 or 8 bytes
enum        its tag number
optional    one presence byte, then the payload when present
struct      every field in declaration order, nothing else
union(enum) the tag number, then the active payload
array       every element, no length (the type carries it)
slice       LEB128 length, then the elements ([]u8 verbatim)
```

Field names never reach the file, so adding, removing, or reordering any
snapshot field changes the format, as does reordering any enum the snapshot
holds. All of it is a `file_version` bump. Enum tags and lengths are checked
on load: an unknown tag or a length reaching past the end of the file is
`error.CorruptProjectFile`, never a partial read or an allocation sized by a
hostile file.

That byte stream is then deflated (zlib container, level 9) and it is the
compressed form that lands in the file. A snapshot is enormously
repetitive - runs of defaulted fields, near-identical notes and FX params -
so this is worth far more than any cleverness in the encoding itself: the
demo project is 13 KB encoded and 0.75 KB compressed. Loading caps the
inflated size, so a small file cannot ask for an unbounded allocation, and
verifies the zlib adler32 by hand, since Zig's inflate parses that footer
without comparing it.

The audio cache is not deflated on top of this. Its blobs are FLAC or a
SoundFont's own bytes, both already compressed, and loading slices them
straight out of the file buffer.

## Saving

`persist.save` writes to a unique temporary sibling and renames it over the target, so a
crash or power loss mid-write can never corrupt an existing project file:
the rename is the only step that touches the real path, it's atomic on
every platform wstudio targets, and it covers the project and every sample
in it at once. The snapshot offset is written as zeroes up front and patched
in place after the blobs land, since its value isn't known until then.

## Versioning policy

This build reads and writes **format 83**, set by `file_version` in
`src/persist/types.zig`. Keep `version` first in `Snapshot`. After checking
the compressed stream, the loader reads that number before interpreting the
rest of the snapshot. A different number returns `error.UnsupportedVersion`.
Opening a project never converts it.

The encoding is positional, so there is no such thing as an unknown field to
skip: anything that doesn't line up fails the load instead of silently
dropping sound or changing behavior. Numeric clamps and bounds checks remain
because they protect against corrupt and hand-edited values.

**Bump `file_version` for every schema or semantic change**, including new
fields and enum members.

### Converting across a bump

Run `wstudio --version` to see the format your build reads. If a project is
newer, get the build that saved it or update to rolling. A JSON export from a
newer format cannot be imported into an older build.

For an older project, **keep the original**. When rolling moves to a new
format, the previous release keeps its files on GitHub under `format-<n>`,
where `<n>` is the number in the error. For example, after format 83 retires,
look for `format-83` in [Releases](https://github.com/zexk/wstudio/releases).
Only formats published through rolling have these downloads.

1. Open a copy with the matching build. Use `:unfreeze` on any frozen tracks
   you want to edit later, then save the copy. A frozen track contains a
   second binary snapshot that the JSON converter carries through unchanged.
2. In an empty folder, put the copy under the name `song.wsj`. Use the
   matching build to run `wstudio convert song.wsj song.json`.
3. With the new build, run `wstudio convert song.json new.wsj`. Check the
   warnings about dropped fields and listen to `new.wsj` before replacing
   anything. The export includes the audio cache.

Format 82 predates rolling. Build commit `4a6611339a1e` to export it.
Earlier formats, including beta.9 projects, predate `convert`. Keep their
original build and any sample folders. Use `:bounce mix.wav` in that build
to save the mix. Beta.9 also has `wstudio render-stems song.wsj stems`.

### Maintaining the converter

Added fields take their declared defaults and need nothing more. A new field
without one fails the import (`error.MissingField`) until a migration
supplies it. Removed fields are dropped and named on stderr. A rename, a
renamed enum tag, or a value whose meaning changed shows up as a dropped
field next to a defaulted one: handle it with an entry in `migrations` in
`src/persist/convert.zig`, which edits the JSON from the old version's shape
into the new one before it is parsed. A test sends the example songs in
`demos/` through the converter and requires identical bytes on re-import.

## Format history

Version 79 makes saved per-note pitch-bend values unbounded. Version 78 adds
a fixed-capacity per-note pitch-bend curve to melodic notes.

Version 77 gives the guitar amp a MODEL and a TIGHT param, appended to
`AmpSnap`. Version 76 makes an audio track its own instrument kind.
Version 80 stores a frozen rack's serialized source state and source-track
index so freeze survives save/load without retaining live DSP objects.
Version 83 saves the Utility FX MONO BELOW crossover, which earlier versions
dropped.

Version 82 moves external detector routing from Compressor to a dedicated Sidechain FX.

Version 81 records whether rendered audio loops outside song mode.

Version 75 adds the guitar amp FX unit. Its snapshot sits mid-union rather
than at the end, so every FX tag after it renumbers - a version 74 file
would decode its crusher as an amp, its chorus as a crusher, and so on down
the list, which is exactly what the hard version check exists to stop.

Version 74 makes a drum pad's saved `retrig` flag audible: a pad now honours
its three-way `PlayMode` the way a slice already did, where before every hit
cut the previous one regardless. Version 73 gives a synth macro a name.

Version 72 adds Reverb FX impulse mode. Version 71 adds standalone Crossover
FX. Version 70 adds Utility FX loudness
compensation. Version 69 adds Utility FX
noise generation. Version 68 adds sample-accurate
delay to Utility FX. Version 67 gives each
synth envelope stage its own curve.

Version 66 adds per-band EQ enable switches.

Version 65 adds two rack units, the expander and the clipper.

Version 64 gives the gate the compressor's detector shaping (`sc_mode`,
`sc_hpf_hz`, `sc_lpf_hz`).

Version 63 adds the limiter's automatic level regulation (`alr`, its knee
and its release).

Version 62 adds the EQ's `analog` flag, which designs its peaking bands by
matched Z-transform instead of the RBJ cookbook.

Version 61 stores cached audio as FLAC instead of 16-bit WAV. Lossless
against what version 60 stored, and roughly half the bytes.

Version 60 deflates the snapshot section. `demo.wsj` went from 13 KB to
754 bytes.

Version 59 replaces the pretty-printed JSON snapshot with the binary
encoding described above. The container, the audio cache, and the snapshot
types are unchanged; only the bytes after `snap_offset` are different. The
curated `demo.wsj` went from 151 KB to 13 KB.

Version 58 moves user sample audio from a sidecar directory into the `.wsj`
itself and wraps the JSON in the container described above. A version-57
project and its `<stem>_samples/` directory cannot be loaded by this build.

Version 57 adds curvature to sampler edit fades.

Version 56 adds sampler envelope curvature and linear/equal-power audio clip
fade curves.

Version 55 makes synth modulation targets rack-aware. A matrix row with
`fx_instance_id == 0` stores a synth parameter id in `dest`; a nonzero instance
stores that exact FX unit's local `dsp/fx_params.zig` index instead.

## Snapshot notes

Bundled wavetable identities (`SynthSnap.wt_bundled` and OSC B/C counterparts)
select `basic` by default.

Version 54 removes standalone oscillator modulation fields. Ring, AM, and FM
are oscillator warp types, and OSC C gains matching warp controls.

Version 53 removes oscillator `waveform` and pulse-width fields. Every main
oscillator now reads its waveform table. Basic sine, triangle, saw, and square
shapes are frames 0 through 3 of bundled `basic` table and `wt_pos` selects or
morphs between them.

`SynthParamAutomationSnap.instance_id` selects what a lane automates: 0 (the
default) targets the clip's track's own instrument, so `param_id` indexes
`PolySynth.setParamAbsolute` (see `dsp/synth.zig`'s `automatable_params`); a
nonzero value targets a specific FX unit in the track's chain by its stable
`instance_id`, with `param_id` then indexing that unit's own
`dsp/fx_params.zig` table instead.

`DrumSnap.kit` names the factory kit flavour the machine was last set to
(`dsp/drum_kit.zig`'s `variants`). Its pads are generated on load rather
than stored, so a kit costs a name in the snapshot and no audio at all; only
user-loaded audio reaches the cache. An unknown name loads with whatever
per-pad `used`
flags describe, which for a machine left on the blank `init` kit is
nothing at all.

Drum patterns and drum arrangement clips optionally store `steps_per_beat`.
Its default is 4 (a 1/16-note grid); values through 32 give grids as fine as
1/128 notes. Loading normalizes every value to 32 ticks per beat in memory;
editor grid changes never rewrite note positions or pattern lengths.

## Tempo and meter maps

`tempo_bpm`, `beats_per_bar`, and `meter_denominator` define song defaults.
`tempo_points` stores beat-positioned BPM changes; `ramp_to_next` makes BPM
linear in beat space until next point. `meter_points` stores beat-positioned
numerator and denominator changes. Denominators must be powers of two through
32. Map beats are quarter-note units regardless of active denominator.

## Audio cache

A pad's audio is either generated from its kit (nothing stored beyond the
params and the kit name) or **user-loaded**, in which case saving exports it
into the audio cache as mono 16-bit FLAC. Each blob is keyed by its
position: `t<track>p<pad>.flac` for a drum pad, `t<track>clip.flac` for a
standalone sampler clip, `t<track>oscA.flac`/`oscB.flac`/`oscC.flac` for a
synth oscillator's imported wavetable (same section, since it's the same
"variable-size audio blob that shouldn't live inline in the snapshot"
problem),
and `t<track>.sf2` for a loaded SoundFont, which is always stored verbatim.
Loading keeps the original 16-bit FLAC bytes for unchanged audio. Different
encoders can produce different bytes for the same samples.

A key is a name, not a promise about the bytes: loading identifies each blob
from its own contents, so any format libsndfile decodes works. Saving falls
back to the 16-bit WAV it used through version 60 if the libsndfile it was
built against can't write FLAC, rather than failing the save.

SoundFont snapshots may instead name a bundled `library` id. Bundled SFZ/FLAC
banks are part of the wstudio installation, so they need no cached copy.

Arrangement audio sources use `source-<id>.flac`. Regions store stable source
ids plus nondestructive source offsets and lengths. Only sources some clip
still names - as its region or as one of that region's alternate takes - are
written, so the recording `:consolidate` or `:comp` baked over does not stay
in the file forever.

The pad's `sample_file` field holds an `audio_cache` key, not a path: nothing
about a sample's storage depends on where the `.wsj` lives, so a project can
be moved, copied, or mailed as one file.

Every save rewrites the whole cache, so a sample that moved between pads or
belonged to a deleted track simply isn't in the new file. There is no
orphan-sweeping step and no way to accumulate stale audio. The flip side is
that a large SoundFont is rewritten on every save.

Loading is best-effort per pad: a missing key, or an entry whose extent falls
outside the cache section, leaves that pad on its shipped/generated audio
with every other param (gain, ADSR, trim, and the rest) still applied from
the snapshot. A corrupt entry degrades one pad's sound; it never fails the
whole project load.

## External plugin failures

CLAP and VST3 snapshots use transactional hard failure, unlike cached
samples. Missing binary, missing saved plugin ID or class ID, malformed state,
or rejected state aborts project loading. Frontends build a replacement session
before touching active session, so failed reload leaves every current track,
automation target, and history entry unchanged.

CLAP identity is binary path plus stable plugin ID. VST3 identity is bundle
path plus 32-character class ID. Empty CLAP state means no state stream. VST3
keeps component and controller streams separate, including when either stream
is empty.
