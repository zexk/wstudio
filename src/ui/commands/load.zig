//! Content-loading `:` commands split out of commands.zig - synth/drum-kit
//! presets, sample/wavetable/soundfont/clip/slice loading, BPM-sync tuning,
//! and the euclidean-adjacent pad-length/chop-random tools that share their
//! loading path.

const std = @import("std");
const ws = @import("wstudio");
const types = ws.types;
const engine_mod = ws.engine;
const dsp = ws.dsp.device;
const DrumMachine = ws.dsp.DrumMachine;
const Sampler = ws.dsp.Sampler;
const Slicer = ws.dsp.Slicer;
const cmd_mod = @import("../cmd.zig");
const config_mod = @import("../../config.zig");
const app_mod = @import("../app.zig");
const App = app_mod.App;
const history = @import("../history.zig");
const piano_ed = @import("../editors/piano.zig");
const preset_ed = @import("../editors/preset_picker.zig");
const spectrum_ed = @import("../editors/fx_editor.zig");
const theory = ws.theory;
const pattern_mod = ws.dsp.pattern;
const user_presets = @import("../user_presets.zig");
const user_drum_kits = @import("../user_drum_kits.zig");
const help_view = @import("../help.zig");
const cu = @import("util.zig");
const commands = @import("../commands.zig");
const path_buf_len = commands.path_buf_len;
const parseFiniteFloat = commands.parseFiniteFloat;
const expandHome = commands.expandHome;

const resolveTrack = cu.resolveTrack;
const cursorDrumTrack = cu.cursorDrumTrack;
const cursorDrumMachine = cu.cursorDrumMachine;
const readFileForLoad = cu.readFileForLoad;
const loadPadFromPath = cu.loadPadFromPath;
const stemOf = cu.stemOf;
const cursorSlicerTrack = cu.cursorSlicerTrack;
const cursorSlicer = cu.cursorSlicer;

/// The standalone Sampler on the cursor's track, or null.
pub fn cursorSampler(app: *App) ?*Sampler {
    const track = resolveTrack(app);
    if (track >= app.session.racks.items.len) return null;
    // zig fmt: off
    return switch (app.session.racks.items[track].instrument) {
        .sampler => |*s| s, else => null,
    };
}

/// The PolySynth on the cursor's track, or null.
pub fn cursorSynth(app: *App) ?*ws.dsp.PolySynth {
    const track = resolveTrack(app);
    if (track >= app.session.racks.items.len) return null;
    return switch (app.session.racks.items[track].instrument) {
        .poly_synth => |*s| s, else => null,
        // zig fmt: on
    };
}

/// The SoundfontPlayer on the cursor's track, or - if the soundfont editor
/// is open - the one being edited. Null when neither is a soundfont track.
pub fn cursorSoundfont(app: *App) ?*ws.dsp.SoundfontPlayer {
    const t = cursorSoundfontTrack(app) orelse return null;
    return switch (app.session.racks.items[t].instrument) {
        .soundfont, .acoustic => |*sf| sf,
        else => null,
    };
}

/// The track `cursorSoundfont` resolves to. Both soundfont kinds share one
/// player and one editor, so the lookup is shared too; only `activeScope`
/// below cares which of the two it landed on.
pub fn cursorSoundfontTrack(app: *App) ?usize {
    const track = resolveTrack(app);
    if (track >= app.session.racks.items.len) return null;
    return switch (app.session.racks.items[track].instrument) {
        .soundfont, .acoustic => track,
        else => null,
    };
}

/// Offer commands for the same instrument the handlers will edit.
pub fn activeScope(app: *App) cmd_mod.Scope {
    const track = resolveTrack(app);
    if (track >= app.session.racks.items.len) return .any;
    return switch (app.session.racks.items[track].instrument) {
        .drum_machine => .drum,
        .sampler => .sampler,
        .poly_synth => .synth,
        .slicer => .slicer,
        .soundfont => .soundfont,
        .acoustic => .acoustic,
        .clap, .vst3 => .plugin,
        .empty, .audio => .any,
    };
}

/// Appends " (genre1/genre2)" for the genre tags in `tags` (everything past
/// the always-present "wstudio" tag at index 0). Writes nothing if there are
/// no genre tags (e.g. the "init" preset).
pub fn writeGenres(w: *std.Io.Writer, tags: []const []const u8) std.Io.Writer.Error!void {
    if (tags.len <= 1) return;
    try w.writeAll(" (");
    try preset_ed.writeGenreTags(w, tags);
    try w.writeAll(")");
}

/// `:synth-preset [name]` - apply a factory patch (see `dsp/synth_presets.zig`)
/// or a user-saved one (see `tui/user_presets.zig`) to the cursor track's
/// synth. No args, or an unknown name, lists the available preset names
/// instead of guessing. User presets are checked first, so saving under a
/// factory name overrides it for `:synth-preset` (the factory list itself
/// is compiled-in and never touched).
pub fn cmdSynthPreset(app: *App, args: []const u8) void {
    const trimmed = std.mem.trim(u8, args, " ");
    if (trimmed.len == 0) {
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        for (app.user_synth_presets.items, 0..) |p, i| {
            if (i > 0) w.writeAll(", ") catch break;
            w.print("{s}*", .{p.name}) catch break;
        }
        for (ws.dsp.synth_presets.presets, 0..) |p, i| {
            if (i > 0 or app.user_synth_presets.items.len > 0) w.writeAll(", ") catch break;
            w.writeAll(p.name) catch break;
            writeGenres(&w, p.tags) catch break;
        }
        const marker: []const u8 = if (app.user_synth_presets.items.len > 0) " (* = saved)" else "";
        app.setStatus("synth presets{s}: {s}", .{ marker, w.buffered() });
        return;
    }
    const user = user_presets.find(app.user_synth_presets.items, trimmed);
    const factory = ws.dsp.synth_presets.findPreset(trimmed);
    if (user == null and factory == null) {
        app.setStatus("synth-preset: unknown '{s}' - :synth-preset lists names", .{trimmed});
        return;
    }
    _ = cursorSynth(app) orelse {
        app.setStatus("synth-preset: select a synth track first", .{});
        return;
    };
    const track = resolveTrack(app);
    const rack = app.session.racks.items[track];
    // Replaces the patch and the whole FX chain - same full-rack backup the
    // sample load below takes, so an audition can be undone.
    var backup = history.captureTrackKindSwap(app, track) orelse {
        app.setStatus("synth-preset: out of memory", .{});
        return;
    };
    const displaced = if (user) |preset|
        user_presets.apply(app.allocator, rack, preset, app.session.project.sample_rate) catch |e| {
            backup.deinit(app.allocator);
            app.setStatus("synth-preset: {s}", .{@errorName(e)});
            return;
        }
    else
        ws.persist.applySynthPreset(app.allocator, rack, factory.?, app.session.project.sample_rate) catch |e| {
            backup.deinit(app.allocator);
            app.setStatus("synth-preset: {s}", .{@errorName(e)});
            return;
        };
    history.push(app, backup);
    app.session.syncTrackChain(@intCast(track), rack);
    app.session.retireFxChain(displaced);
    app.dirty = true;
    app.setStatus("synth preset: {s}", .{trimmed});
}

/// `:synth-preset-save <name>` - snapshot the cursor track's current synth
/// params (`PolySynth.toPatch`) and persist them under `name`, overwriting
/// any existing saved preset of the same name (case-insensitive).
pub fn cmdSynthPresetSave(app: *App, args: []const u8) void {
    const name = std.mem.trim(u8, args, " ");
    if (name.len == 0) {
        app.setStatus("usage: synth-preset-save <name>", .{});
        return;
    }
    const s = cursorSynth(app) orelse {
        app.setStatus("synth-preset-save: select a synth track first", .{});
        return;
    };
    const track = resolveTrack(app);
    const rack = app.session.racks.items[track];
    user_presets.upsert(app.allocator, app.io, &app.user_synth_presets, name, s.toPatch(), &rack.fx, app.session.project.sample_rate) catch |e| {
        app.setStatus("synth-preset-save: failed to save ({s})", .{@errorName(e)});
        return;
    };
    app.setStatus("saved synth preset: {s}", .{name});
}

/// `:synth-macro <1-4> [name]` - name one of the cursor synth's macro knobs,
/// or clear the name by passing none. A macro means whatever its matrix rows
/// fan out to, so an unnamed one is unreadable until you move it and listen;
/// the name is what the editor shows in place of "macro n".
pub fn cmdSynthMacro(app: *App, args: []const u8) void {
    const trimmed = std.mem.trim(u8, args, " ");
    const split = std.mem.indexOfScalar(u8, trimmed, ' ') orelse trimmed.len;
    const slot = std.fmt.parseInt(u8, trimmed[0..split], 10) catch 0;
    if (slot < 1 or slot > 4) {
        app.setStatus("usage: synth-macro <1-4> [name]", .{});
        return;
    }
    const s = cursorSynth(app) orelse {
        app.setStatus("synth-macro: select a synth track first", .{});
        return;
    };
    const name = std.mem.trim(u8, trimmed[split..], " ");
    const label = &s.macro_labels[slot - 1];
    const next = ws.dsp.synth.MacroLabel.init(name);
    if (!std.mem.eql(u8, label.slice(), next.slice())) {
        history.push(app, .{ .macro_name = .{ .track = @intCast(app.cursor), .slot = slot - 1, .label = label.* } });
        label.* = next;
    }
    if (name.len == 0) {
        app.setStatus("macro {d}: name cleared", .{slot});
    } else {
        app.setStatus("macro {d}: {s}", .{ slot, s.macro_labels[slot - 1].slice() });
    }
}

/// `:drum-kit [name]` - regenerate all 8 pads of the cursor track's drum
/// machine from a procedural kit variant (see `dsp/drum_kit.zig`'s
/// `variants` table), or apply a user-saved kit's tuning (name/gain/pan/
/// pitch/ADSR/choke - see `tui/user_drum_kits.zig`) onto whatever's already
/// loaded there. No args, or an unknown name, lists the available names.
/// User kits are checked first, so saving under a factory name shadows it
/// for `:drum-kit` (the factory list itself is compiled-in and never
/// touched) - same precedence `:synth-preset` already established.
pub fn cmdDrumKit(app: *App, args: []const u8) void {
    const trimmed = std.mem.trim(u8, args, " ");
    if (trimmed.len == 0) {
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        for (app.user_drum_kits.items, 0..) |k, i| {
            if (i > 0) w.writeAll(", ") catch break;
            w.print("{s}*", .{k.name}) catch break;
        }
        for (ws.dsp.drum_kit.variants, 0..) |v, i| {
            if (i > 0 or app.user_drum_kits.items.len > 0) w.writeAll(", ") catch break;
            w.writeAll(v.name) catch break;
            writeGenres(&w, v.tags) catch break;
        }
        const marker: []const u8 = if (app.user_drum_kits.items.len > 0) " (* = saved)" else "";
        app.setStatus("drum kits{s}: {s}", .{ marker, w.buffered() });
        return;
    }
    // Resolve the track, not just the machine: `cursorDrumTrack` falls back
    // to `drum_track` in the grid view, and the undo backup below has to name
    // the same one.
    const kit_track = cursorDrumTrack(app) orelse {
        app.setStatus("drum-kit: select a drum-machine track first", .{});
        return;
    };
    const dm = &app.session.racks.items[kit_track].instrument.drum_machine;
    // A kit rewrites all 8 pads' tuning, so it takes the same full-rack
    // backup a sample load does - otherwise a kit tried "just to hear it"
    // discards the pads the user tuned by hand, with no way back.
    if (user_drum_kits.find(app.user_drum_kits.items, trimmed)) |kit| {
        const backup = history.captureTrackKindSwap(app, kit_track) orelse {
            app.setStatus("drum-kit: out of memory", .{});
            return;
        };
        dm.applyPadTune(&kit.pads);
        history.push(app, backup);
        app.dirty = true;
        app.setStatus("drum kit (saved): {s}", .{trimmed});
        return;
    }
    const variant = for (&ws.dsp.drum_kit.variants) |*v| {
        if (std.ascii.eqlIgnoreCase(v.name, trimmed)) break v;
    } else {
        app.setStatus("drum-kit: unknown '{s}' - :drum-kit lists names", .{trimmed});
        return;
    };
    var backup = history.captureTrackKindSwap(app, kit_track) orelse {
        app.setStatus("drum-kit: out of memory", .{});
        return;
    };
    dm.loadKitVariant(variant) catch |e| {
        backup.deinit(app.allocator);
        app.setStatus("drum-kit: {s}", .{@errorName(e)});
        return;
    };
    history.push(app, backup);
    app.dirty = true;
    app.setStatus("drum kit: {s}", .{trimmed});
}

/// `:drum-kit-save <name>` - snapshot the cursor track's drum machine pads
/// 0-7's tuning (name/gain/pan/pitch/ADSR/choke-group - the same 8-pad
/// shape factory kits use) and persist it under `name`, overwriting any
/// existing saved kit of the same name (case-insensitive). No audio is
/// captured; see `tui/user_drum_kits.zig`'s own doc comment for why.
pub fn cmdDrumKitSave(app: *App, args: []const u8) void {
    const name = std.mem.trim(u8, args, " ");
    if (name.len == 0) {
        app.setStatus("usage: drum-kit-save <name>", .{});
        return;
    }
    const dm = cursorDrumMachine(app) orelse {
        app.setStatus("drum-kit-save: select a drum-machine track first", .{});
        return;
    };
    user_drum_kits.upsert(app.allocator, app.io, &app.user_drum_kits, name, dm.tunePads()) catch |e| {
        app.setStatus("drum-kit-save: failed to save ({s})", .{@errorName(e)});
        return;
    };
    app.setStatus("saved drum kit: {s}", .{name});
}

/// Load the kind of audio represented by the current view. Arrangement is
/// the one special case within an instrument scope: a sampler WAV becomes a
/// stamped whole clip there, while it replaces the playable sample elsewhere.
/// Public so empty editors can reuse this routing for enter.
pub fn cmdLoad(app: *App, args: []const u8) void {
    switch (app.view) {
        .arrangement => {
            if (app.cursor < app.session.racks.items.len and app.session.racks.items[app.cursor].instrument == .sampler)
                return cmdLoadClip(app, args);
            return cmdImportAudio(app, args);
        },
        .synth_editor => return cmdLoadWavetable(app, args),
        .slicer_grid => return cmdLoadSlice(app, args),
        // The editor is shared by both soundfont kinds; only the .sf2 one
        // has a file to load, so let the scope switch below sort them out.
        .soundfont_editor => if (app.soundfont_track < app.session.racks.items.len and
            app.session.racks.items[app.soundfont_track].instrument == .soundfont)
        {
            return cmdLoadSoundfont(app, args);
        },
        else => {},
    }
    switch (activeScope(app)) {
        .drum, .sampler => cmdLoadSample(app, args),
        .synth => cmdLoadWavetable(app, args),
        .slicer => cmdLoadSlice(app, args),
        .soundfont => cmdLoadSoundfont(app, args),
        // Acoustic tracks play bundled banks only - there's no file to load,
        // so point at the two ways to pick one instead.
        .acoustic => app.setStatus("load: acoustic tracks pick a bundled bank - f: browse, or :library <name>", .{}),
        .any, .plugin => app.setStatus("load: {s}", .{app.missingInstrumentHint() orelse "select a sampler, slicer, drum, synth or SoundFont track"}),
    }
}

pub fn cmdPreset(app: *App, args: []const u8) void {
    switch (activeScope(app)) {
        .synth => cmdSynthPreset(app, args),
        .drum => cmdDrumKit(app, args),
        .soundfont => cmdSfPreset(app, args),
        .acoustic => cmdLibrary(app, args),
        else => app.setStatus("preset: select a synth, drum, SoundFont, or acoustic track first", .{}),
    }
}

pub fn cmdPresetSave(app: *App, args: []const u8) void {
    switch (activeScope(app)) {
        .synth => cmdSynthPresetSave(app, args),
        .drum => cmdDrumKitSave(app, args),
        else => app.setStatus("preset-save: select a synth or drum track first", .{}),
    }
}

/// Sample loading targets the cursor pad on a drum-machine track or the
/// single Sampler on a sampler track. Drum wins if both somehow match, the
/// same precedence `activeScope` uses.
pub fn cmdLoadSample(app: *App, args: []const u8) void {
    const trimmed = std.mem.trim(u8, args, " ");
    if (cursorDrumMachine(app) != null) {
        const pad_idx: u8 = @intCast(app.drum_cursor[0]);
        if (trimmed.len == 0) {
            app.openBrowser(.{ .load_pad = pad_idx });
            return;
        }
        var path_buf: [path_buf_len]u8 = undefined;
        loadPadFromPath(app, pad_idx, expandHome(&path_buf, trimmed));
        return;
    }
    if (cursorSampler(app) == null) {
        app.setStatus("load: select a drum-machine or sampler track first", .{});
        return;
    }
    if (trimmed.len == 0) {
        app.openBrowser(.load_sample);
        return;
    }
    var path_buf: [path_buf_len]u8 = undefined;
    loadSampleFromPath(app, expandHome(&path_buf, trimmed));
}

/// The file browser's `a`: decode the WAV under the cursor into the engine's
/// off-mixer preview voice and play it, so a sample can be heard before it's
/// picked. Nothing about the project changes - no track, no dirty flag.
pub fn auditionPath(app: *App, path: []const u8) void {
    const data = readFileForLoad(app, "audition", path) orelse return;
    defer app.allocator.free(data);
    const stem = stemOf(path);
    const preview = &app.session.engine.preview;
    const samples = ws.dsp.pad.decodeWav(preview.allocator, data, preview.sample_rate) catch |e| {
        app.setStatus("audition: {s}: {s}", .{ stem, @errorName(e) });
        return;
    };
    // A previous factory audition may have left its trim and pitch on the voice.
    preview.setSamples(samples, stem);
    _ = app.session.engine.send(.preview_play);
    app.setStatus("audition: {s}", .{stem});
}

/// Shared by `:load <file>` and the file browser's sample-load
/// purpose (the browser hands over an already-resolved path - no `~` to
/// expand).
pub fn loadSampleFromPath(app: *App, path: []const u8) void {
    const track = resolveTrack(app);
    const s = cursorSampler(app) orelse {
        app.setStatus("load: select a sampler track first", .{});
        return;
    };
    const data = readFileForLoad(app, "load", path) orelse return;
    defer app.allocator.free(data);
    const stem = stemOf(path);
    var backup = history.captureTrackKindSwap(app, track) orelse {
        app.setStatus("load: out of memory", .{});
        return;
    };
    s.loadWav(data, stem) catch |e| {
        backup.deinit(app.allocator);
        app.setStatus("load: parse error: {s}", .{@errorName(e)});
        return;
    };
    s.pad.user_sample = true;
    history.push(app, backup);
    if (s.detectRootNote()) |r| {
        var nbuf: [8]u8 = undefined;
        app.setStatus("sample loaded: {s} (root {s} detected)", .{ stem, ws.midi.noteName(r.note, &nbuf) });
    } else {
        app.setStatus("sample loaded: {s}", .{stem});
    }
}

/// Which oscillator slot `:load` targets when invoked from inside
/// the synth editor: whichever section `app.synth_cursor` currently sits in
/// (the WAVETABLE section's own three rows included). Any other view (or an
/// unrecognized id) falls back to OSC A - the single-target convention
/// `:load` already uses for instruments with only one
/// possible destination.
pub fn oscSlotForCursor(id: u16) ws.dsp.PolySynth.OscSlot {
    return switch (id) {
        6...13, 40, 43, 44, 186, 252 => .b,
        14, 15, 50...58, 187, 253 => .c,
        else => .a,
    };
}

pub fn cmdLoadWavetable(app: *App, args: []const u8) void {
    if (cursorSynth(app) == null) {
        app.setStatus("load: select a synth track first", .{});
        return;
    }
    const slot = if (app.view == .synth_editor)
        oscSlotForCursor(app.synth_cursor)
    else
        .a;
    const trimmed = std.mem.trim(u8, args, " ");
    if (trimmed.len == 0) {
        app.openBrowser(.{ .load_wavetable = slot });
        return;
    }
    var path_buf: [path_buf_len]u8 = undefined;
    loadWavetableFromPath(app, slot, expandHome(&path_buf, trimmed));
}

/// Shared by `:load <file>` and the file browser's wavetable-load
/// purpose (the browser hands over an already-resolved path - no `~` to
/// expand).
pub fn loadWavetableFromPath(app: *App, slot: ws.dsp.PolySynth.OscSlot, path: []const u8) void {
    const s = cursorSynth(app) orelse {
        app.setStatus("load: select a synth track first", .{});
        return;
    };
    const data = readFileForLoad(app, "load", path) orelse return;
    defer app.allocator.free(data);
    var table = ws.dsp.wavetable.fromWav(app.allocator, data) catch |e| {
        app.setStatus("load: parse error: {s}", .{@errorName(e)});
        return;
    };
    var bundled: ?ws.dsp.synth.BundledWavetable = null;
    s.swapWavetable(slot, &table, &bundled);
    history.push(app, .{ .wavetable = .{ .track = @intCast(app.cursor), .slot = slot, .table = table, .bundled = bundled } });
    app.setStatus("wavetable loaded into osc {s}: {s}", .{ @tagName(slot), std.fs.path.basename(path) });
}

/// The `.soundfont` player specifically - `.acoustic` shares the type but
/// plays bundled banks, so a .sf2 must never be loaded into one (see
/// cmdLibrary's mirror-image guard).
pub fn cursorSf2(app: *App) ?*ws.dsp.SoundfontPlayer {
    const track = cursorSoundfontTrack(app) orelse return null;
    return switch (app.session.racks.items[track].instrument) {
        .soundfont => |*sf| sf,
        else => null,
    };
}

pub fn cmdLoadSoundfont(app: *App, args: []const u8) void {
    if (cursorSf2(app) == null) {
        app.setStatus("load: select a soundfont track first", .{});
        return;
    }
    const trimmed = std.mem.trim(u8, args, " ");
    if (trimmed.len == 0) {
        app.openBrowser(.load_soundfont);
        return;
    }
    var path_buf: [path_buf_len]u8 = undefined;
    loadSoundfontFromPath(app, expandHome(&path_buf, trimmed));
}

/// Shared by `:load <file.sf2>` and the file browser's soundfont-load
/// purpose (the browser hands over an already-resolved path - no `~` to
/// expand).
pub fn loadSoundfontFromPath(app: *App, path: []const u8) void {
    const sf = cursorSf2(app) orelse {
        app.setStatus("load: select a soundfont track first", .{});
        return;
    };
    const data = readFileForLoad(app, "load", path) orelse return;
    defer app.allocator.free(data);
    const track = cursorSoundfontTrack(app).?;
    const old = sf.replaceSf2(data) catch |e| {
        app.setStatus("load: parse error: {s}", .{@errorName(e)});
        return;
    };
    history.push(app, .{ .sample_bank = .{ .track = @intCast(track), .bank = old } });
    if (sf.presetCount() == 0) {
        app.setStatus("soundfont loaded: {s} (no presets found)", .{std.fs.path.basename(path)});
    } else {
        app.setStatus("soundfont loaded: {s}  preset: {s}", .{ std.fs.path.basename(path), sf.presetName() });
    }
}

pub fn cmdLibrary(app: *App, args: []const u8) void {
    // Acoustic only: a fully-typed out-of-scope command still dispatches
    // (see cmd.Scope), and letting it push a bundled bank into a .sf2 track
    // would leave a SoundFont instrument playing content it can't browse.
    const track = cursorSoundfontTrack(app) orelse {
        app.setStatus("library: select an acoustic track first", .{});
        return;
    };
    if (app.session.racks.items[track].instrument != .acoustic) {
        app.setStatus("library: select an acoustic track first", .{});
        return;
    }
    const name = std.mem.trim(u8, args, " ");
    const id = std.meta.stringToEnum(ws.dsp.builtin_library.Id, name) orelse {
        app.setStatus("usage: library <" ++ ws.dsp.builtin_library.id_names ++ ">", .{});
        return;
    };
    if (!preset_ed.loadLibrary(app, @intCast(track), id)) return;
    app.setStatus("library loaded: {s}", .{id.label()});
}

/// `:sf-preset <bank> <program>` - jump straight to a preset by its MIDI
/// bank/program pair, for users who already know the numbers rather than
/// stepping the PRESET param row one at a time.
pub fn cmdSfPreset(app: *App, args: []const u8) void {
    const sf = cursorSoundfont(app) orelse {
        app.setStatus("sf-preset: select a soundfont track first", .{});
        return;
    };
    var it = std.mem.tokenizeAny(u8, args, " ");
    const bank_s = it.next() orelse {
        app.setStatus("usage: sf-preset <bank> <program>", .{});
        return;
    };
    const program_s = it.next() orelse {
        app.setStatus("usage: sf-preset <bank> <program>", .{});
        return;
    };
    if (it.next() != null) {
        app.setStatus("usage: sf-preset <bank> <program>", .{});
        return;
    }
    const bank = std.fmt.parseInt(u16, bank_s, 10) catch {
        app.setStatus("sf-preset: bank must be a number", .{});
        return;
    };
    const program = std.fmt.parseInt(u16, program_s, 10) catch {
        app.setStatus("sf-preset: program must be a number", .{});
        return;
    };
    const index = if (sf.font) |*font| font.findPreset(bank, program) else null;
    if (index) |i| {
        preset_ed.selectSoundfontPreset(app, @intCast(cursorSoundfontTrack(app).?), sf, i);
    } else {
        app.setStatus("sf-preset: no preset at bank {d} program {d}", .{ bank, program });
        return;
    }
    app.setStatus("preset: {s} (bank {d} program {d})", .{ sf.presetName(), bank, program });
}

pub fn cmdLoadClip(app: *App, args: []const u8) void {
    const trimmed = std.mem.trim(u8, args, " ");
    if (trimmed.len == 0) {
        if (cursorSampler(app) == null) {
            app.setStatus("load: select a sampler track first", .{});
            return;
        }
        app.openBrowser(.load_clip);
        return;
    }
    var path_buf: [path_buf_len]u8 = undefined;
    loadClipFromPath(app, expandHome(&path_buf, trimmed));
}

/// Shared by `:load <file>` and the file browser's clip-load purpose.
/// "Audio clips" reuse the standalone Sampler + PatternPlayer wholesale
/// rather than a bespoke instrument: load the WAV, replace the track's live
/// pattern with one whole-clip note (Sampler ignores note-off, so the note
/// just needs to outlast the loop filter in `Session.rebuildSongData`), and
/// stamp it straight into the arrangement at the cursor bar, a one-command
/// "drop this audio on the timeline" instead of hand-placing a note and
/// stamping separately.
pub fn loadClipFromPath(app: *App, path: []const u8) void {
    const track = resolveTrack(app);
    const s = cursorSampler(app) orelse {
        app.setStatus("load: select a sampler track first", .{});
        return;
    };
    const data = readFileForLoad(app, "load", path) orelse return;
    defer app.allocator.free(data);
    const stem = stemOf(path);
    var backup = history.captureTrackKindSwap(app, track) orelse {
        app.setStatus("load: out of memory", .{});
        return;
    };
    s.loadWav(data, stem) catch |e| {
        backup.deinit(app.allocator);
        app.setStatus("load: parse error: {s}", .{@errorName(e)});
        return;
    };
    s.pad.user_sample = true;

    const bpm = @max(app.session.project.tempo_bpm, 1.0);
    const sr: f64 = @floatFromInt(app.session.project.sample_rate);
    const beats = @as(f64, @floatFromInt(s.pad.samples.len)) * bpm / (sr * 60.0);
    const length_beats = @max(beats, 1.0);
    const notes = [_]pattern_mod.Note{.{ .pitch = s.root_note, .start_beat = 0.0, .duration_beat = length_beats, .velocity = 1.0 }};
    app.session.racks.items[track].pattern_player.?.setNotes(&notes, length_beats);

    app.session.stampClipAtTick(track, app.arr_cursor_bar *| app.arr_grid.ticks()) catch {
        history.push(app, backup);
        app.dirty = true;
        app.setStatus("load: stamp failed; undo restores previous sample", .{});
        return;
    };
    history.push(app, backup);
    if (app.session.song_mode) app.session.rebuildSongData();

    app.dirty = true;
    app.setStatus("clip loaded: {s} ({d:.1} beats, bar {d})", .{ stem, length_beats, app.session.project.barAtTick(app.arr_cursor_bar *| app.arr_grid.ticks()).bar +| 1 });
}

pub fn cmdLoadSlice(app: *App, args: []const u8) void {
    const trimmed = std.mem.trim(u8, args, " ");
    if (trimmed.len == 0) {
        if (cursorSlicer(app) == null) {
            app.setStatus("load: select a slicer track first", .{});
            return;
        }
        app.openBrowser(.load_slice);
        return;
    }
    var path_buf: [path_buf_len]u8 = undefined;
    loadSliceFromPath(app, expandHome(&path_buf, trimmed));
}

/// Shared by `:load <file>` and the file browser's slice-load purpose.
/// `reset_slices = true` - an interactively-loaded clip's old slice
/// boundaries (fractions of the PREVIOUS clip's length) are meaningless
/// against new audio, so this always re-chops with a fresh `:slice`
/// afterward (unlike the session-restore path in persist.zig, which keeps
/// the saved boundaries - see `Slicer.loadWav`'s own doc comment).
pub fn loadSliceFromPath(app: *App, path: []const u8) void {
    const track = cursorSlicerTrack(app) orelse {
        app.setStatus("load: select a slicer track first", .{});
        return;
    };
    const sl = &app.session.racks.items[track].instrument.slicer;
    const data = readFileForLoad(app, "load", path) orelse return;
    defer app.allocator.free(data);
    const stem = stemOf(path);
    // A layout snapshot borrows the audio that loadWav is about to free.
    var backup = history.captureTrackKindSwap(app, track) orelse {
        app.setStatus("load: out of memory", .{});
        return;
    };
    sl.loadWav(data, stem, true) catch |e| {
        backup.deinit(app.allocator);
        app.setStatus("load: parse error: {s}", .{@errorName(e)});
        return;
    };
    history.push(app, backup);
    clampSlicerCursor(app, sl);
    app.setStatus("clip loaded: {s}  :chop or :slice <n>", .{stem});
}

pub fn cmdSlice(app: *App, args: []const u8) void {
    const track = cursorSlicerTrack(app) orelse {
        app.setStatus("slice: select a slicer track first", .{});
        return;
    };
    const sl = &app.session.racks.items[track].instrument.slicer;
    if (!sl.hasAudio()) {
        app.setStatus("slice: load audio first", .{});
        return;
    }
    var words = std.mem.tokenizeScalar(u8, args, ' ');
    const n = std.fmt.parseInt(u16, words.next() orelse "", 10) catch 0;
    const beats: ?f64 = if (words.next()) |text| parseFiniteFloat(f64, text) catch 0 else null;
    if (n == 0 or n > Slicer.max_slices or words.next() != null or (beats != null and beats.? <= 0)) {
        app.setStatus("slice: usage :slice <1-{d}> [beats]", .{Slicer.max_slices});
        return;
    }
    const seconds = @as(f64, @floatFromInt(sl.samples.len)) / @as(f64, @floatFromInt(sl.sample_rate));
    const clip_beats = app.session.project.beatAtSeconds(seconds);
    // A render's length rounds to whole frames, so its own beat count can
    // land a hair past the end.
    if (beats) |b| if (b > clip_beats + 0.01) {
        app.setStatus("slice: clip is only {d:.2} beats", .{clip_beats});
        return;
    };
    history.recordSlicerLayout(app, track);
    sl.sliceSpan(@intCast(n), if (beats) |b| @floatCast(app.session.project.secondsAtBeat(b) / seconds) else 1.0);
    clampSlicerCursor(app, sl);
    app.dirty = true;
    if (beats) |b| app.setStatus("sliced the first {d} beats into {d}", .{ b, sl.slice_count }) else app.setStatus("sliced into {d}", .{sl.slice_count});
}

/// `:chop [1-9] [ms]` - re-chop the loaded clip at detected transients. The
/// optional sensitivity defaults to 5; higher finds more (softer) hits. `ms`
/// is the least time between two cuts.
pub fn cmdChop(app: *App, args: []const u8) void {
    const track = cursorSlicerTrack(app) orelse {
        app.setStatus("chop: select a slicer track first", .{});
        return;
    };
    const sl = &app.session.racks.items[track].instrument.slicer;
    if (!sl.hasAudio()) {
        app.setStatus("chop: load audio first", .{});
        return;
    }
    var words = std.mem.tokenizeScalar(u8, args, ' ');
    const sensitivity: u8 = if (words.next()) |text| std.fmt.parseInt(u8, text, 10) catch 0 else 5;
    const gap_ms: f32 = if (words.next()) |text| parseFiniteFloat(f32, if (std.mem.endsWith(u8, text, "ms")) text[0 .. text.len - 2] else text) catch -1 else 0;
    if (sensitivity < 1 or sensitivity > 9 or gap_ms < 0 or words.next() != null) {
        app.setStatus("chop: usage :chop [1-9] [min ms between cuts] (sensitivity, default 5)", .{});
        return;
    }
    history.recordSlicerLayout(app, track);
    const n = sl.chopTransients(sensitivity, gap_ms / 1000.0);
    clampSlicerCursor(app, sl);
    app.dirty = true;
    if (n <= 1 and gap_ms > 0)
        app.setStatus("chop: no second cut {d:.0} ms or more after the start", .{gap_ms})
    else if (n <= 1)
        app.setStatus("chop: no transients found - try a higher sensitivity (:chop 1-9)", .{})
    else
        app.setStatus("chopped into {d} slices (sensitivity {d})", .{ n, sensitivity });
}

/// `:pad-len <n|off>` - give the cursor lane (a drum pad or a slice) its own
/// loop length, so it wraps early and drifts against the rest of the pattern
/// (Elektron's per-track lengths). `off`, or any length at or past the
/// pattern's own, puts the row back on the pattern.
pub fn cmdPadLen(app: *App, args: []const u8) void {
    const g = cu.cursorStepGrid(app) orelse {
        app.setStatus("pad-len: select a drum-machine or slicer track first", .{});
        return;
    };
    const step_count = switch (g.inst) {
        inline else => |inst| inst.step_count,
    };
    const trimmed = std.mem.trim(u8, args, " ");
    const len: u16 = if (std.mem.eql(u8, trimmed, "off"))
        0
    else
        std.fmt.parseInt(u16, trimmed, 10) catch {
            app.setStatus("pad-len: usage :pad-len <1-{d}|off>", .{step_count});
            return;
        };
    if (trimmed.len == 0) {
        app.setStatus("pad-len: usage :pad-len <1-{d}|off>", .{step_count});
        return;
    }
    cu.recordStepGrid(app, g);
    const own = switch (g.inst) {
        inline else => |inst| blk: {
            inst.setLaneLen(g.lane, len);
            break :blk inst.laneLen(g.lane);
        },
    };
    app.dirty = true;
    const name = cu.laneName(g);
    if (own == 0)
        app.setStatus("{s}: follows the pattern ({d} steps)", .{ name, step_count })
    else
        app.setStatus("{s}: loops over {d} of {d} steps", .{ name, own, step_count });
}

/// `:bpm-sync [clip-bpm]` - fit the cursor track's clip to project tempo and
/// key. Tempo rides `stretch_ratio` (warp) and key rides pitch, so the two
/// don't compete for the one control: a loop can land on the grid AND in the
/// project's key. Works on a slicer (every slice gets the same warp and
/// tune, they share one clip) and on a standalone sampler; a drum machine's
/// pads are one-shots, not loops, so there is nothing to fit there.
///
/// The clip's own tempo comes from its file name when it declared one
/// (`tempo.bpmFromName`), else from the detector, and an explicit argument
/// beats both - the detector is wrong or silent on most real loop material,
/// so it is the last resort rather than the first. Key resolves the same
/// way: the name, then `pitch.detect`.
///
/// Rewrites every slice's pitch, so a `:spread` ramp does not survive a sync.
pub fn cmdBpmSync(app: *App, args: []const u8) void {
    const trimmed = std.mem.trim(u8, args, " ");
    const forced: ?f32 = if (trimmed.len == 0) null else parseFiniteFloat(f32, trimmed) catch {
        app.setStatus("bpm-sync: usage :bpm-sync [clip-bpm]", .{});
        return;
    };
    if (forced) |b| if (!(b > 0.0)) {
        app.setStatus("bpm-sync: clip BPM must be positive", .{});
        return;
    };

    const project_bpm: f32 = @floatCast(@max(app.session.project.tempo_bpm, 1.0));

    if (cursorSlicerTrack(app)) |track| {
        const sl = &app.session.racks.items[track].instrument.slicer;
        if (!sl.hasAudio()) {
            app.setStatus("bpm-sync: load a sample first", .{});
            return;
        }
        const clip_bpm = forced orelse clipTempo(sl.clip_bpm, sl.samples, sl.sample_rate);
        const tune = tuneToProjectRoot(app, sl.samples, sl.sample_rate, sl.clip_root);
        if (clip_bpm == null and tune == null) {
            app.setStatus("bpm-sync: no clear pulse or pitch - pass BPM and set :scale", .{});
            return;
        }
        history.recordSlicer(app, track);
        // Stretch is only touched when the tempo is actually known, so a
        // key-only sync leaves a hand-dialled warp alone. Pitch always is:
        // zeroing it is what releases the control from tempo duty.
        var warp: ?ws.dsp.pad.WarpMethod = null;
        if (clip_bpm) |b| {
            sl.stretchAll(ws.dsp.tempo.stretchToTempo(b, project_bpm));
            // The method only matters once the ratio is off 1.0, so it rides
            // along with the stretch rather than being set on its own.
            warp = warpForClip(sl.samples, sl.sample_rate, sl.clip_root);
            sl.warpAll(warp.?);
        }
        sl.pitchAll(tune orelse 0);
        app.dirty = true;
        reportSync(app, clip_bpm, project_bpm, tune, tempoSource(forced, sl.clip_bpm), warp);
        return;
    }

    const track = resolveTrack(app);
    if (track < app.session.racks.items.len and
        app.session.racks.items[track].instrument == .sampler)
    {
        const smp = &app.session.racks.items[track].instrument.sampler;
        const clip_bpm = forced orelse clipTempo(smp.clip_bpm, smp.pad.samples, smp.sample_rate);
        const tune = tuneToProjectRoot(app, smp.pad.samples, smp.sample_rate, smp.clip_root);
        if (clip_bpm == null and tune == null) {
            app.setStatus("bpm-sync: no clear pulse or pitch - pass BPM and set :scale", .{});
            return;
        }
        var warp: ?ws.dsp.pad.WarpMethod = null;
        if (clip_bpm) |b| {
            if (history.captureSamplerSync(app, @intCast(track))) |state|
                history.push(app, .{ .param_nudge = state });
            _ = app.session.engine.send(.{ .set_track_param_abs = .{
                .track = @intCast(track),
                .id = ws.dsp.pad.stretch_id,
                .value = ws.dsp.tempo.stretchToTempo(b, project_bpm),
            } });
            // Same material-picks-the-algorithm rule as the slicer arm.
            warp = warpForClip(smp.pad.samples, smp.sample_rate, smp.clip_root);
            _ = app.session.engine.send(.{ .set_track_param_abs = .{
                .track = @intCast(track),
                .id = ws.dsp.pad.warp_method_id,
                .value = @floatFromInt(@intFromEnum(warp.?)),
            } });
        }
        if (tune) |semitones| {
            if (clip_bpm == null) history.recordParamSet(app, @intCast(track), ws.dsp.pad.pitch_id);
            _ = app.session.engine.send(.{ .set_track_param_abs = .{
                .track = @intCast(track),
                .id = ws.dsp.pad.pitch_id,
                .value = semitones,
            } });
        }
        app.dirty = true;
        reportSync(app, clip_bpm, project_bpm, tune, tempoSource(forced, smp.clip_bpm), warp);
        return;
    }

    app.setStatus("bpm-sync: select a slicer or sampler track first", .{});
}

/// The clip's own tempo: what its file name declared, else what the detector
/// can find in the audio, else nothing. Name first because it is right far
/// more often - see `tempo.bpmFromName`.
fn clipTempo(name_bpm: f32, samples: []const f32, sample_rate: u32) ?f32 {
    if (name_bpm > 0.0) return name_bpm;
    const r = ws.dsp.tempo.detect(samples, sample_rate) orelse return null;
    return r.bpm;
}

/// The warp algorithm that suits the clip's material, the way the Akai
/// stretcher's presets split percussion from vocals: a clip with a clear
/// pitch is a tone, anything else is a beat. `pitch.detect` is the same test
/// `tuneToProjectRoot` leans on, and finds no pitch at all in most loop
/// material - so a break falls through to `.beats` and its 16 ms grains snap
/// to the attacks, while a vocal or a keys phrase gets the 60 ms grains that
/// don't buzz a sustained tail. A key in the file name says "melodic" outright
/// and skips the analysis.
fn warpForClip(samples: []const f32, sample_rate: u32, name_root: ?u4) ws.dsp.pad.WarpMethod {
    if (name_root != null) return .tones;
    return if (ws.dsp.pitch.detect(samples, sample_rate) != null) .tones else .beats;
}

fn tempoSource(forced: ?f32, name_bpm: f32) []const u8 {
    if (forced != null) return "given";
    return if (name_bpm > 0.0) "from name" else "detected";
}

/// `:bpm-sync`'s one status line, shared by both instrument arms. Names where
/// the tempo came from: the three sources disagree often enough that "85 BPM"
/// alone doesn't say whether to trust the result.
fn reportSync(app: *App, clip_bpm: ?f32, project_bpm: f32, tune: ?f32, source: []const u8, warp: ?ws.dsp.pad.WarpMethod) void {
    const b = clip_bpm orelse {
        app.setStatus("sync: tune {d:.2} st; no tempo in the name and no clear pulse", .{tune.?});
        return;
    };
    // A tempo was found, so the warp arm ran too - naming the method it chose
    // is the only way the pick is visible without opening the slice params.
    const w = ws.dsp.pad.warp_method_names[@intFromEnum(warp orelse .tones)];
    if (tune) |semitones|
        app.setStatus("sync: {d:.1} -> {d:.1} BPM ({s}, {s}), tune {d:.2} st", .{ b, project_bpm, source, w, semitones })
    else
        app.setStatus("sync: {d:.1} -> {d:.1} BPM ({s}, {s}); no project key or clip key", .{ b, project_bpm, source, w });
}

/// Semitones that put the clip's root on the project scale's, or null when
/// the project has no scale or nothing says what key the clip is in.
/// `name_root` is what the file name declared (`pitch.rootFromName`); it
/// wins over analysis, which finds no pitch at all in most loop material.
pub fn tuneToProjectRoot(app: *const App, samples: []const f32, sample_rate: u32, name_root: ?u4) ?f32 {
    const scale = app.session.project.scale orelse return null;
    if (name_root) |root| return tuneToRoot(scale.root, .{ .note = root, .cents = 0 });
    const detected = ws.dsp.pitch.detect(samples, sample_rate) orelse return null;
    return tuneToRoot(scale.root, detected);
}

pub fn tuneToRoot(root: u4, detected: ws.dsp.pitch.Result) f32 {
    var delta = @as(i32, root) - @as(i32, detected.note % 12);
    if (delta > 6) delta -= 12;
    if (delta < -6) delta += 12;
    return @as(f32, @floatFromInt(delta)) - detected.cents / 100.0;
}

test "tuneToRoot takes shortest pitch-class shift and corrects cents" {
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), tuneToRoot(0, .{ .note = 70, .cents = 0 }), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -2.25), tuneToRoot(10, .{ .note = 60, .cents = 25 }), 1e-6);
}

test "warpForClip sends tones to pitched material and beats to noise" {
    const sr: u32 = 48_000;
    var tone: [sr]f32 = undefined;
    for (&tone, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(sr));
        s.* = @sin(2.0 * std.math.pi * 220.0 * t);
    }
    var noise: [sr]f32 = undefined;
    var rng = std.Random.DefaultPrng.init(0x5eed);
    for (&noise) |*s| s.* = rng.random().floatNorm(f32) * 0.25;

    try std.testing.expectEqual(ws.dsp.pad.WarpMethod.tones, warpForClip(&tone, sr, null));
    try std.testing.expectEqual(ws.dsp.pad.WarpMethod.beats, warpForClip(&noise, sr, null));
    // A key in the file name is taken at its word, analysis never runs.
    try std.testing.expectEqual(ws.dsp.pad.WarpMethod.tones, warpForClip(&noise, sr, 0));
}

/// `:chop-random [n]` - Serato's "Set Random": chop into n slices at random
/// boundaries instead of transients or an even grid. Seeded off the frame
/// clock, so rolling it twice in a row gives two different chops.
pub fn cmdChopRandom(app: *App, args: []const u8) void {
    const track = cursorSlicerTrack(app) orelse {
        app.setStatus("chop-random: select a slicer track first", .{});
        return;
    };
    const sl = &app.session.racks.items[track].instrument.slicer;
    if (!sl.hasAudio()) {
        app.setStatus("chop-random: load audio first", .{});
        return;
    }
    const trimmed = std.mem.trim(u8, args, " ");
    const n: u16 = if (trimmed.len == 0) 8 else std.fmt.parseInt(u16, trimmed, 10) catch 0;
    if (n < 1 or n > Slicer.max_slices) {
        app.setStatus("chop-random: usage :chop-random [1-{d}] (default 8)", .{Slicer.max_slices});
        return;
    }
    history.recordSlicerLayout(app, track);
    var prng = std.Random.DefaultPrng.init(@bitCast(@as(i64, @truncate(app.now_ns))));
    const made = sl.chopRandom(@intCast(n), prng.random());
    clampSlicerCursor(app, sl);
    app.dirty = true;
    app.setStatus("rolled {d} random slices", .{made});
}

fn clampSlicerCursor(app: *App, sl: *const Slicer) void {
    app.slicer_cursor[0] = @min(app.slicer_cursor[0], sl.slice_count -| 1);
}

/// `:spread [semitones]` - ramp playback pitch across a slicer's slices or a
/// drum machine's pads, one step per slot, so a single chop becomes playable
/// chromatically down the grid. Negative steps ramp down.
pub fn cmdSpread(app: *App, args: []const u8) void {
    const trimmed = std.mem.trim(u8, args, " ");
    const step: f32 = if (trimmed.len == 0) 1.0 else parseFiniteFloat(f32, trimmed) catch {
        app.setStatus("spread: usage :spread [semitones] (default 1)", .{});
        return;
    };
    if (cursorSlicerTrack(app)) |track| {
        const sl = &app.session.racks.items[track].instrument.slicer;
        history.recordSlicer(app, track);
        sl.spreadPitch(step);
        app.dirty = true;
        app.setStatus("spread {d:.2} st across {d} slices", .{ step, sl.slice_count });
        return;
    }
    if (cursorDrumTrack(app)) |track| {
        const dm = &app.session.racks.items[track].instrument.drum_machine;
        const backup = history.captureDrumSpread(app, track);
        dm.spreadPitch(step);
        history.push(app, backup);
        app.dirty = true;
        app.setStatus("spread {d:.2} st across the kit", .{step});
        return;
    }
    app.setStatus("spread: select a slicer or drum track first", .{});
}

/// `:import-audio <file>` - decode an audio file into a project audio source
/// and drop it on the cursor track's lane at the arrangement cursor. The
/// counterpart to recording: both end up as an `AudioRegion` clip over a
/// shared `AudioSource`, so every clip command (`:clip-gain`, `:clip-fade`,
/// `:clip-stretch`, ...) applies to an imported clip unchanged.
///
/// An `empty` track is promoted to `audio` on the way, the way dropping a
/// sample on FL's playlist creates an Audio Clip channel for it. Any other
/// instrument keeps its kind: the engine renders a lane's regions alongside
/// whatever the chain produces (see `Engine.renderOneTrack`), so importing
/// onto a synth track layers rather than replaces.
pub fn cmdImportAudio(app: *App, args: []const u8) void {
    const trimmed = std.mem.trim(u8, args, " ");
    if (trimmed.len == 0) {
        app.openBrowser(.import_audio);
        return;
    }
    var path_buf: [path_buf_len]u8 = undefined;
    importAudioFromPath(app, expandHome(&path_buf, trimmed));
}

/// Shared by `:import-audio <file>` and the browser's `.import_audio`
/// purpose (which hands over an already-resolved path).
pub fn importAudioFromPath(app: *App, path: []const u8) void {
    const track = app.cursor;
    if (track >= app.session.racks.items.len) {
        app.setStatus("import-audio: no track under the cursor", .{});
        return;
    }

    // Already imported in this session: reuse the source rather than decode
    // and store the samples a second time. This is what makes placing one
    // one-shot across a whole bar line cost a clip each, not a copy each.
    if (app.session.project.audioSourceByPath(path)) |existing| {
        const source = app.session.project.audioSource(existing).?;
        const frames = source.samples.len / @max(source.channel_count, 1);
        placeImportedClip(app, track, existing, frames, source.sample_rate, path);
        return;
    }

    const data = readFileForLoad(app, "import-audio", path) orelse return;
    defer app.allocator.free(data);
    const parsed = ws.wav.parseInterleavedAlloc(app.allocator, data) catch |e| {
        app.setStatus("import-audio: parse error: {s}", .{@errorName(e)});
        return;
    };
    defer app.allocator.free(parsed.samples);
    // Same ceiling `AudioSource` and the engine's region renderer carry: a
    // region mixes one or two channels, never a surround file's six.
    if (parsed.channel_count == 0 or parsed.channel_count > 2) {
        app.setStatus("import-audio: {d} channels, expected mono or stereo", .{parsed.channel_count});
        return;
    }
    const source_frames = parsed.samples.len / parsed.channel_count;
    if (source_frames == 0) {
        app.setStatus("import-audio: '{s}' holds no audio", .{std.fs.path.basename(path)});
        return;
    }

    const source_id = app.session.project.addAudioSource(
        path,
        parsed.sample_rate,
        parsed.channel_count,
        parsed.samples,
    ) catch {
        app.setStatus("import-audio: out of memory", .{});
        return;
    };
    placeImportedClip(app, track, source_id, source_frames, parsed.sample_rate, path);
}

/// Drop one clip over `source_id` on `track`'s lane at the arrangement
/// cursor, promoting an empty track to an audio one on the way.
fn placeImportedClip(
    app: *App,
    track: usize,
    source_id: u32,
    source_frames: usize,
    source_rate: u32,
    path: []const u8,
) void {
    // The file's own rate, not the project's: `renderAudioLane` resamples by
    // the ratio between them, so the clip has to span the frames the file
    // will actually occupy on this timeline, not the frames it holds.
    const project_rate = @max(app.session.project.sample_rate, 1);
    const timeline_frames = (@as(u64, source_frames) * project_rate) / @max(source_rate, 1);

    const start_tick = @min(app.arr_cursor_bar, std.math.maxInt(u32) / @max(app.arr_grid.ticks(), 1)) * app.arr_grid.ticks();
    const start_frame = app.session.project.framesAtBeat(ws.time_grid.tickToBeat(start_tick));
    const beats = app.session.project.beatAtFrames(start_frame +| timeline_frames) -
        app.session.project.beatAtFrames(start_frame);
    const length_ticks: u32 = @max(1, @as(u32, @intFromFloat(@min(
        @ceil(beats * ws.time_grid.ticks_per_beat - 1e-9),
        @as(f64, @floatFromInt(std.math.maxInt(u32) - start_tick)),
    ))));

    const promote = app.session.racks.items[track].instrument == .empty;
    if (promote) {
        var backup = history.captureTrackKindSwap(app, track) orelse {
            app.setStatus("import-audio: out of memory backing up track", .{});
            return;
        };
        _ = app.session.changeInstrumentKind(track, .audio) catch |err| {
            backup.deinit(app.allocator);
            app.setStatus("import-audio: {s}", .{@errorName(err)});
            return;
        };
        history.push(app, backup);
        app.exitStaleEditors();
    }

    const lane = app.session.arrangement.lane(track) orelse {
        app.setStatus("import-audio: track {d} has no lane", .{track + 1});
        return;
    };
    // The instrument swap already owns the original lane.
    if (!promote) history.recordLane(app, @intCast(track));
    lane.place(app.allocator, ws.Clip.initAudio(start_tick, length_ticks, .{
        .source_id = source_id,
        .source_start_frame = 0,
        .source_length_frames = source_frames,
    })) catch {
        app.setStatus("import-audio: out of memory placing the clip", .{});
        return;
    };
    if (app.session.song_mode) app.session.rebuildSongData();
    app.dirty = true;
    const secs = @as(f64, @floatFromInt(source_frames)) / @as(f64, @floatFromInt(@max(source_rate, 1)));
    app.setStatus("imported {s} ({d:.1}s) at bar {d}", .{ stemOf(path), secs, app.session.project.barAtTick(start_tick).bar +| 1 });
}
