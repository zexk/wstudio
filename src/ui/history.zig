//! App-side undo/redo glue over the model in undo.zig: pre-edit captures
//! (melodic pattern, drum bank, arrangement lane), swap-restore application,
//! and the u/U entry points shared by every editing view.

const std = @import("std");
const ws = @import("wstudio");
const pattern_mod = ws.dsp.pattern;
const synth_mod = ws.dsp.synth;
const undo_mod = @import("undo.zig");
const App = @import("app.zig").App;
const step_grid = @import("editors/step_grid.zig");
const spectrum = @import("editors/fx_editor.zig");

/// Record a pre-edit snapshot; null (capture failed / target invalid)
/// simply records nothing - undo is best-effort, never blocks the edit.
/// The edit that follows happens either way, so the session goes dirty here.
pub fn push(app: *App, entry: ?undo_mod.Entry) void {
    // A different edit ends the previous batch even without a focus change.
    flushParamNudge(app);
    flushFxNudge(app);
    app.dirty = true;
    if (entry) |e| app.history.push(app.allocator, e);
}

/// Snapshot one track's live melodic pattern, remembering an active
/// clip link on that track so undo restores the clip as well.
pub fn captureMelodic(app: *App, track: u16) ?undo_mod.Entry {
    if (track >= app.session.racks.items.len or
        app.session.racks.items[track].pattern_player == null) return null;
    const pp = &app.session.racks.items[track].pattern_player.?;
    var buf: [pattern_mod.max_notes]pattern_mod.Note = undefined;
    const count = pp.copyNotes(&buf);
    const notes = app.allocator.dupe(pattern_mod.Note, buf[0..count]) catch return null;
    const link: ?undo_mod.ClipLocation = if (app.piano_clip_link) |l|
        (if (l.track == track) .{ .tick = l.start_tick, .layer = l.layer } else null)
    else
        null;
    return .{ .melodic = .{
        .track = track,
        .length_beats = pp.length_beats,
        .notes = notes,
        .link = link,
        .clip = if (link) |location| .{ .location = location } else null,
    } };
}

pub fn captureNewPhrase(app: *App, track: u16) ?undo_mod.Entry {
    var entry = captureMelodic(app, track) orelse return null;
    const lane = captureLane(app, track) orelse {
        entry.deinit(app.allocator);
        return null;
    };
    entry.melodic.clip = null; // the lane already owns this copy
    entry.melodic.lane_clips = lane.lane.clips;
    return entry;
}

/// Pre-edit wrapper for command-layer callers (`:clear`).
pub fn recordMelodic(app: *App, track: u16) void {
    push(app, captureMelodic(app, track));
}

pub fn captureMidiImport(app: *App, track: u16) ?undo_mod.Entry {
    const melodic_entry = captureMelodic(app, track) orelse return null;
    var melodic = melodic_entry.melodic;
    var event_buf: [pattern_mod.max_midi_events]pattern_mod.MidiEvent = undefined;
    const pp = &app.session.racks.items[track].pattern_player.?;
    const event_count = pp.copyMidiEvents(&event_buf);
    const midi_events = app.allocator.dupe(pattern_mod.MidiEvent, event_buf[0..event_count]) catch {
        melodic.deinit(app.allocator);
        return null;
    };
    const tempo_points = app.allocator.dupe(ws.time_map.TempoPoint, app.session.project.tempo_points.items) catch {
        melodic.deinit(app.allocator);
        app.allocator.free(midi_events);
        return null;
    };
    return .{ .midi_import = .{
        .melodic = melodic,
        .midi_events = midi_events,
        .tempo_bpm = app.session.project.tempo_bpm,
        .tempo_points = tempo_points,
    } };
}

fn melodicClipAt(app: *App, track: u16, location: undo_mod.ClipLocation) ?*ws.Clip.Melodic {
    const lane = app.session.arrangement.lane(track) orelse return null;
    const clip = lane.clipStartingAt(location.tick, location.layer) orelse return null;
    if (clip.content != .melodic) return null;
    return &clip.content.melodic;
}

fn restoreMelodic(app: *App, m: undo_mod.MelodicState, displaced: *undo_mod.MelodicState) void {
    const pp = &app.session.racks.items[m.track].pattern_player.?;
    pp.setNotes(m.notes, m.length_beats);
    if (m.scale) |scale| {
        displaced.scale = .{ .value = app.session.project.scale };
        app.session.project.scale = scale.value;
    }
    displaced.clip = null;
    if (m.clip) |clip| {
        const content = clip.displaced orelse ws.Clip.Melodic{ .notes = m.notes, .length_beats = m.length_beats };
        if (clip.displaced != null) app.allocator.free(m.notes);
        if (melodicClipAt(app, m.track, clip.location)) |live| {
            displaced.clip = .{ .location = clip.location, .displaced = live.* };
            live.* = content;
            if (app.session.song_mode) app.session.rebuildSongData();
        } else app.allocator.free(content.notes);
    } else app.allocator.free(m.notes);
    if (m.link) |loc| {
        app.piano_track = m.track;
        app.piano_clip_link = if (melodicClipAt(app, m.track, loc) != null)
            .{ .track = m.track, .start_tick = loc.tick, .layer = loc.layer }
        else
            null;
    } else if (app.piano_clip_link) |link| {
        if (link.track == m.track) app.piano_clip_link = null;
    }
    if (app.piano_track == m.track) @import("editors/piano.zig").clampCursor(app);
}

fn stampAt(app: *App, track: u16, loc: undo_mod.ClipLocation) ?*ws.Clip.Drum {
    const lane = app.session.arrangement.lane(track) orelse return null;
    const clip = lane.clipStartingAt(loc.tick, loc.layer) orelse return null;
    return if (clip.content == .drum) &clip.content.drum else null;
}

fn captureStamp(app: *App, track: u16) !undo_mod.StampState {
    const link = app.stamp_link orelse return .{};
    if (link.track != track) return .{};
    const loc = undo_mod.ClipLocation{ .tick = link.start_tick, .layer = link.layer };
    var copy = (stampAt(app, track, loc) orelse return .{}).*;
    copy.midi = try ws.dsp.DrumMachine.dupeMidi(app.allocator, &copy.midi);
    return .{ .link = loc, .clip = .{ .location = loc, .content = copy } };
}

fn restoreStamp(app: *App, track: u16, saved: undo_mod.StampState, displaced: *undo_mod.StampState) void {
    // Redo must swap this same stamp even if a different one is open now.
    displaced.deinit(app.allocator);
    if (saved.clip) |c| {
        if (stampAt(app, track, c.location)) |live| {
            displaced.clip = .{ .location = c.location, .content = live.* };
            live.* = c.content;
            if (app.session.song_mode) app.session.rebuildSongData();
        } else {
            var orphan = c.content;
            ws.dsp.DrumMachine.freeMidi(app.allocator, &orphan.midi);
        }
    }
    if (app.stamp_link) |link| {
        if (link.track == track) app.stamp_link = null;
    }
    if (saved.link) |loc| {
        if (stampAt(app, track, loc) != null)
            app.stamp_link = .{ .track = track, .start_tick = loc.tick, .layer = loc.layer };
    }
}

/// Snapshot one drum machine's whole pattern bank. Every captured slot's
/// `midi` is a fresh, independent heap copy (`variantData` itself returns a
/// borrowed view into the live machine, so this dupes before storing) -
/// the undo entry must own its own data, since the live pattern keeps
/// changing (and its old buffers keep getting freed) underneath it.
pub fn captureDrum(app: *App, track: u16) ?undo_mod.Entry {
    if (track >= app.session.racks.items.len) return null;
    const dm = switch (app.session.racks.items[track].instrument) {
        .drum_machine => |*d| d,
        else => return null,
    };
    var st: undo_mod.DrumState = .{
        .track = track,
        .variants = [_]ws.dsp.DrumMachine.Variant{.{}} ** ws.dsp.DrumMachine.max_variants,
        .variant_count = dm.variant_count,
        .variant = dm.variant,
        .pad_len = dm.pad_len,
    };
    for (0..dm.variant_count) |i| {
        const v = dm.variantData(@intCast(i)); // borrowed view - dupe before storing
        st.variants[i] = .{
            .midi = ws.dsp.DrumMachine.dupeMidi(app.allocator, &v.midi) catch {
                for (st.variants[0..i]) |*done| ws.dsp.DrumMachine.freeMidi(app.allocator, &done.midi);
                return null;
            },
            .step_count = v.step_count,
            .steps_per_beat = v.steps_per_beat,
        };
    }
    st.stamp = captureStamp(app, track) catch {
        st.deinit(app.allocator);
        return null;
    };
    return .{ .drum = st };
}

/// Pre-edit wrapper for command-layer callers (`:euclid`, `:rotate`, ...).
pub fn recordDrum(app: *App, track: u16) void {
    push(app, captureDrum(app, track));
}

pub fn captureDrumSpread(app: *App, track: u16) ?undo_mod.Entry {
    if (track >= app.session.racks.items.len) return null;
    const inst = &app.session.racks.items[track].instrument;
    if (inst.* != .drum_machine) return null;
    var state = undo_mod.DrumSpreadState{ .track = track };
    for (&inst.drum_machine.pads, &state.pads) |*slot, *saved| {
        const sampler = if (slot.*) |*s| s else continue;
        var values: [undo_mod.DrumSpreadState.ids.len]f32 = undefined;
        for (undo_mod.DrumSpreadState.ids, &values) |id, *v| v.* = sampler.paramValue(id).?;
        saved.* = values;
    }
    return .{ .drum_spread = state };
}

/// Snapshot one slicer's chop layout + whole variant bank (see
/// SlicerState). The active bank slot is stale; read it live via
/// variantData - same rule captureDrum applies.
pub fn captureSlicer(app: *App, track: u16) ?undo_mod.Entry {
    if (track >= app.session.racks.items.len) return null;
    const sl = switch (app.session.racks.items[track].instrument) {
        .slicer => |*s| s,
        else => return null,
    };
    var st: undo_mod.SlicerState = .{
        .track = track,
        .slice_count = sl.slice_count,
        .slices = sl.slices,
        .variants = [_]ws.dsp.Slicer.Variant{.{}} ** ws.dsp.Slicer.max_variants,
        .variant_count = sl.variant_count,
        .variant = sl.variant,
        .slice_len = sl.slice_len,
    };
    for (0..sl.variant_count) |i| {
        const v = sl.variantData(@intCast(i)); // borrowed view - dupe before storing
        st.variants[i] = .{
            .midi = ws.dsp.Slicer.dupeMidi(app.allocator, &v.midi) catch {
                for (st.variants[0..i]) |*done| ws.dsp.Slicer.freeMidi(app.allocator, &done.midi);
                return null;
            },
            .step_count = v.step_count,
            .steps_per_beat = v.steps_per_beat,
        };
    }
    st.stamp = captureStamp(app, track) catch {
        st.deinit(app.allocator);
        return null;
    };
    return .{ .slicer = st };
}

/// Pre-edit wrapper for command-layer callers.
pub fn recordSlicer(app: *App, track: u16) void {
    push(app, captureSlicer(app, track));
}

pub fn recordSlicerLayout(app: *App, track: u16) void {
    var entry = captureSlicer(app, track);
    if (entry) |*e| e.slicer.choke_group = app.session.racks.items[track].instrument.slicer.choke_group;
    push(app, entry);
}

fn swingValue(app: *App, track: u16) ?f32 {
    if (track >= app.session.racks.items.len) return null;
    const rack = app.session.racks.items[track];
    return switch (rack.instrument) {
        .drum_machine => |*dm| dm.swing.load(.monotonic),
        .slicer => |*sl| sl.swing.load(.monotonic),
        else => if (rack.pattern_player) |*pp| pp.swing.load(.monotonic) else null,
    };
}

pub fn recordSwing(app: *App, track: u16, before: f32) void {
    if (swingValue(app, track) != before) push(app, .{ .swing = .{ .track = track, .value = before } });
}

pub fn recordTrackMixer(app: *App, track: u16, field: undo_mod.MixerField, before: f32) void {
    if (track >= app.session.project.tracks.items.len) return;
    const t = app.session.project.tracks.items[track];
    const after = switch (field) {
        .gain => t.gain_db,
        .pan => t.pan,
    };
    if (after != before) push(app, .{ .mixer = .{ .target = .{ .track = track }, .field = field, .value = before } });
}

pub fn recordGroupGain(app: *App, group: u8, before: f32) void {
    const after = (app.session.groups[group] orelse return).gain_db;
    if (after != before) push(app, .{ .mixer = .{ .target = .{ .group = group }, .field = .gain, .value = before } });
}

/// Deep-copies `src` into a freshly-allocated slice, or null on OOM (with
/// every already-duped clip and the slice itself cleaned up first) - shared
/// by captureLane and captureTrackFull's own clip-copy step.
fn dupeClips(allocator: std.mem.Allocator, src: []const ws.Clip) ?[]ws.Clip {
    const out = allocator.alloc(ws.Clip, src.len) catch return null;
    for (src, 0..) |c, i| {
        out[i] = c.dupe(allocator) catch {
            for (out[0..i]) |*done| done.deinit(allocator);
            allocator.free(out);
            return null;
        };
    }
    return out;
}

const RackAndClips = struct {
    rack: *ws.Rack,
    clips: []ws.Clip,
};

fn dupeRackAndClips(app: *App, track_idx: usize) ?RackAndClips {
    if (track_idx >= app.session.racks.items.len) return null;
    const rack = app.session.racks.items[track_idx].dupe(
        app.allocator,
        app.session.project.sample_rate,
        &app.session.engine.transport,
    ) catch return null;
    const lane = app.session.arrangement.lane(track_idx) orelse return .{ .rack = rack, .clips = &.{} };
    const clips = dupeClips(app.allocator, lane.clips.items) orelse {
        rack.deinit(app.allocator);
        app.allocator.destroy(rack);
        return null;
    };
    return .{ .rack = rack, .clips = clips };
}

/// Snapshot one arrangement lane's clips (deep copies).
pub fn captureLane(app: *App, track: u16) ?undo_mod.Entry {
    const lane = app.session.arrangement.lane(track) orelse return null;
    const clips = dupeClips(app.allocator, lane.clips.items) orelse return null;
    return .{ .lane = .{ .track = @intCast(track), .clips = clips } };
}

/// Pre-edit wrapper for command-layer callers.
pub fn recordLane(app: *App, track: u16) void {
    push(app, captureLane(app, track));
}

/// Snapshot the named lanes as one entry, so an arrangement-wide edit
/// undoes in a single step (see `undo.MultiLaneState`). Lanes that don't
/// resolve are skipped; null if none did, which keeps the caller's `push` a
/// no-op rather than recording an empty step. Takes an explicit track list
/// rather than a range because an entry's lanes stop being contiguous once
/// `History.retarget` has dropped a deleted track out of the middle.
pub fn captureLanesOf(app: *App, tracks: []const u16) ?undo_mod.Entry {
    var list: std.ArrayListUnmanaged(undo_mod.LaneState) = .empty;
    for (tracks) |track| {
        const lane = app.session.arrangement.lane(track) orelse continue;
        const clips = dupeClips(app.allocator, lane.clips.items) orelse continue;
        list.append(app.allocator, .{ .track = @intCast(track), .clips = clips }) catch {
            var orphan: undo_mod.LaneState = .{ .track = @intCast(track), .clips = clips };
            orphan.deinit(app.allocator);
            continue;
        };
    }
    if (list.items.len == 0) {
        list.deinit(app.allocator);
        return null;
    }
    const sections = dupeSections(app) orelse {
        for (list.items) |*lane| lane.deinit(app.allocator);
        list.deinit(app.allocator);
        return null;
    };
    return .{ .lanes = .{ .lanes = list, .sections = sections } };
}

/// Deep-copy the project's named sections. Null on OOM, leaving nothing
/// allocated - callers treat that as "no snapshot" rather than a partial one.
fn dupeSections(app: *App) ?[]ws.Section {
    const sections = app.allocator.alloc(ws.Section, app.session.project.sections.items.len) catch return null;
    var copied: usize = 0;
    for (app.session.project.sections.items, sections) |section, *copy| {
        const name = app.allocator.dupe(u8, section.name) catch {
            for (sections[0..copied]) |done| app.allocator.free(done.name);
            app.allocator.free(sections);
            return null;
        };
        copy.* = .{ .tick = section.tick, .name = name };
        copied += 1;
    }
    return sections;
}

fn replaceName(app: *App, target: undo_mod.MixerTarget, name: []const u8) ?undo_mod.Entry {
    const current = switch (target) {
        .track => |idx| if (idx < app.session.project.tracks.items.len) app.session.project.tracks.items[idx].name else return null,
        .group => |idx| (app.session.groups[idx] orelse return null).name,
    };
    const previous = app.allocator.dupe(u8, current) catch return null;
    const result = switch (target) {
        .track => |idx| app.session.project.renameTrack(idx, name),
        .group => |idx| app.session.renameGroup(idx, name),
    };
    result catch {
        app.allocator.free(previous);
        return null;
    };
    return .{ .rename = .{ .target = target, .name = previous } };
}

pub fn rename(app: *App, target: undo_mod.MixerTarget, name: []const u8) bool {
    const previous = replaceName(app, target, name) orelse return false;
    push(app, previous);
    return true;
}

pub fn clipName(track: u16, pad: ?u8, name: []const u8) undo_mod.Entry {
    return .{ .clip_name = .{ .track = track, .pad = pad, .name = ws.dsp.pad.fixedName(ws.dsp.Pad.name_len, name) } };
}

pub fn captureModulation(app: *App) undo_mod.Entry {
    const p = &app.session.project;
    return .{ .modulation = .{ .controllers = p.controllers, .bindings = p.cc_bindings } };
}

pub fn captureRouting(app: *App, track: u16) undo_mod.Entry {
    const t = &app.session.project.tracks.items[track];
    return .{ .routing = .{ .track = track, .group = t.group, .sends = t.sends } };
}

pub fn recordRoutingChange(app: *App, before: undo_mod.Entry) void {
    const t = &app.session.project.tracks.items[before.routing.track];
    if (t.group == before.routing.group and std.meta.eql(t.sends, before.routing.sends)) return;
    if (t.group != before.routing.group) app.invalidateTrackRow();
    push(app, before);
}

pub fn captureLoop(app: *App) undo_mod.Entry {
    const p = &app.session.project;
    return .{ .loop = .{
        .enabled = p.loop_enabled,
        .start = p.loop_start_bar,
        .end = p.loop_end_bar,
        .start_pending = app.arr_loop_start_pending,
    } };
}

pub fn captureTempo(app: *App) ?undo_mod.Entry {
    const p = &app.session.project;
    return .{ .tempo = .{
        .bpm = p.tempo_bpm,
        .points = p.tempo_points.clone(app.allocator) catch return null,
    } };
}

pub fn captureMeter(app: *App) ?undo_mod.Entry {
    const p = &app.session.project;
    return .{ .meter = .{
        .numerator = p.beats_per_bar,
        .denominator = p.meter_denominator,
        .points = p.meter_points.clone(app.allocator) catch return null,
    } };
}

/// Pre-edit wrapper for `:section` / `:section-del` and their Lua twins.
pub fn recordSections(app: *App) void {
    push(app, if (dupeSections(app)) |sections| .{ .sections = sections } else null);
}

/// `captureLanesOf` over a contiguous lane band - what a visual-mode range
/// selection produces.
pub fn captureLanes(app: *App, lo: usize, hi: usize) ?undo_mod.Entry {
    if (hi < lo) return null;
    const tracks = app.allocator.alloc(u16, hi - lo + 1) catch return null;
    defer app.allocator.free(tracks);
    for (tracks, lo..) |*t, track| t.* = @intCast(track);
    return captureLanesOf(app, tracks);
}

/// Pre-edit wrapper for a multi-lane edit.
pub fn recordLanes(app: *App, lo: usize, hi: usize) void {
    push(app, captureLanes(app, lo, hi));
}

/// Install captured sections over the live ones, taking ownership of
/// `sections`. Callers reserve capacity first so this cannot fail midway.
fn restoreSections(app: *App, sections: []ws.Section) void {
    for (app.session.project.sections.items) |section| app.allocator.free(section.name);
    app.session.project.sections.clearRetainingCapacity();
    for (sections) |section| app.session.project.sections.appendAssumeCapacity(section);
    app.allocator.free(sections);
}

/// Install one captured lane's clips over whatever is live there, taking
/// ownership of `l.clips`. Shared by the `.lane` and `.lanes` apply arms;
/// the caller owns the song-data rebuild (a multi-lane restore only wants
/// one at the end).
fn restoreLane(app: *App, l: undo_mod.LaneState) void {
    const lane = app.session.arrangement.lane(l.track) orelse {
        for (l.clips) |*c| c.deinit(app.allocator);
        app.allocator.free(l.clips);
        return;
    };
    lane.clear(app.allocator);
    for (l.clips, 0..) |c, i| {
        // Ownership moves into the lane (captured order is sorted).
        lane.clips.append(app.allocator, c) catch {
            for (l.clips[i..]) |*rest| rest.deinit(app.allocator);
            break;
        };
    }
    app.allocator.free(l.clips);
    // A linked clip may have been replaced or removed.
    if (app.piano_clip_link) |link| {
        if (link.track == l.track) app.piano_clip_link = null;
    }
    if (app.stamp_link) |link| {
        if (link.track == l.track) app.stamp_link = null;
    }
}

fn captureSidechains(app: *App, refs: *undo_mod.TrackReferences, track: u16, target: undo_mod.FxTarget) !void {
    const fx = fxPtrFor(app, target) orelse return;
    for (fx.units.items) |unit| {
        if (unit.payload != .sidechain) continue;
        const src = unit.payload.sidechain.sidechain_source orelse continue;
        if (src.is_group or src.track != track) continue;
        try refs.sidechains.append(app.allocator, .{ .target = target, .unit = unit.instance_id, .pad = src.pad });
    }
}

/// Keep only what Session.remapTrackReferences will remove. Unrelated
/// destinations, bindings and automation must survive the restore.
fn captureTrackReferences(app: *App, track: u16) !undo_mod.TrackReferences {
    var refs: undo_mod.TrackReferences = .{};
    errdefer refs.deinit(app.allocator);
    for (0..app.session.racks.items.len) |i| {
        if (i != track) try captureSidechains(app, &refs, track, .{ .track = @intCast(i) });
    }
    for (0..app.session.groups.len) |i| try captureSidechains(app, &refs, track, .{ .group = @intCast(i) });
    try captureSidechains(app, &refs, track, .master);
    for (app.session.project.controllers, 0..) |slot, i| {
        const c = slot orelse continue;
        var index: usize = 0;
        for (c.targets) |maybe| {
            const t = maybe orelse continue;
            if (t.track == track) try refs.targets.append(app.allocator, .{ .controller = i, .index = index, .target = t });
            index += 1;
        }
    }
    for (app.session.project.cc_bindings, 0..) |slot, i| {
        const binding = slot orelse continue;
        if (binding.target.track == track) try refs.bindings.append(app.allocator, .{ .index = i, .binding = binding });
    }
    for (app.session.mix_automation.items, 0..) |lane, i| {
        if (lane.target != .send_level or lane.target.send_level.track != track) continue;
        try refs.sends.ensureUnusedCapacity(app.allocator, 1);
        var copy = lane;
        copy.points = try app.allocator.dupe(ws.dsp.automation.AutomationPoint, lane.points);
        refs.sends.appendAssumeCapacity(.{ .index = i, .lane = copy });
    }
    return refs;
}

/// Called after the surviving tracks have moved back to their old indices.
fn restoreTrackReferences(app: *App, track: u16, refs: *undo_mod.TrackReferences) void {
    for (refs.sidechains.items) |ref| {
        const fx = fxPtrFor(app, ref.target) orelse continue;
        const unit = fx.findInstance(ref.unit) orelse continue;
        if (unit.payload != .sidechain or unit.payload.sidechain.sidechain_source != null) continue;
        unit.payload.sidechain.sidechain_source = .{ .track = track, .pad = ref.pad };
        syncFxTarget(app, ref.target);
    }
    for (refs.targets.items) |ref| {
        const c = if (app.session.project.controllers[ref.controller]) |*c| c else continue;
        const end = c.freeSlot() orelse continue;
        const i = @min(end, ref.index);
        std.mem.copyBackwards(?ws.dsp.controller.Target, c.targets[i + 1 .. end + 1], c.targets[i..end]);
        c.targets[i] = ref.target;
    }
    for (refs.bindings.items) |ref| {
        const slot = &app.session.project.cc_bindings[ref.index];
        if (slot.* == null) slot.* = ref.binding;
    }
    if (refs.targets.items.len > 0 or refs.bindings.items.len > 0) app.session.syncModulation();
    const lanes = &app.session.mix_automation;
    for (refs.sends.items) |send| {
        lanes.insertAssumeCapacity(@min(send.index, lanes.items.len), send.lane);
        app.session.syncMixAutomationLane(send.lane);
    }
    refs.sends.clearRetainingCapacity(); // points now owned by the session
    refs.deinit(app.allocator);
}

/// Snapshot `track_idx`'s full state (mixer metadata, deep-copied rack,
/// deep-copied arrangement clips) for whole-track undo. Same deep-copy
/// machinery `Session.duplicateTrack` uses (`Rack.dupe`), just captured
/// into an owned undo entry instead of a live sibling track.
pub fn captureTrackFull(app: *App, track_idx: usize) ?undo_mod.TrackFullState {
    if (track_idx >= app.session.racks.items.len) return null;
    const src = app.session.project.tracks.items[track_idx];

    const name = app.allocator.dupe(u8, src.name) catch return null;
    var refs = captureTrackReferences(app, @intCast(track_idx)) catch {
        app.allocator.free(name);
        return null;
    };
    const content = dupeRackAndClips(app, track_idx) orelse {
        refs.deinit(app.allocator);
        app.allocator.free(name);
        return null;
    };

    return .{
        .track = @intCast(track_idx),
        .refs = refs,
        .name = name,
        .gain_db = src.gain_db,
        .pan = src.pan,
        .muted = src.muted,
        .soloed = src.soloed,
        .color = src.color,
        .group = src.group,
        .sends = src.sends,
        .rack = content.rack,
        .clips = content.clips,
    };
}

/// Snapshot `track_idx`'s current rack + arrangement clips (deep copies) -
/// the same `Rack.dupe`/`dupeClips` machinery `captureTrackFull` uses, minus
/// the mixer metadata a `changeInstrumentKind` swap never touches. Feeds
/// `Session.restoreRackAt` to undo/redo `:track-instrument`/`I`.
pub fn captureTrackKindSwap(app: *App, track_idx: usize) ?undo_mod.Entry {
    const content = dupeRackAndClips(app, track_idx) orelse return null;
    return .{ .track_kind_swap = .{ .track = @intCast(track_idx), .rack = content.rack, .clips = content.clips } };
}

/// The live `Fx` chain a stored `FxTarget` points at, or null if the track/
/// group it named is gone. Unlike `spectrum.fxPtr`, this resolves the
/// index baked into the entry rather than `app`'s current eq_track/
/// eq_group cursor, so undo/redo apply correctly even from a different view.
pub fn fxPtrFor(app: *App, target: undo_mod.FxTarget) ?*ws.Fx {
    return switch (target) {
        .track => |t| if (t >= app.session.racks.items.len) null else &app.session.racks.items[t].fx,
        .master => &app.session.master_fx,
        .group => |g| if (g >= ws.engine.max_groups) null else if (app.session.groups[g]) |*grp| &grp.fx else null,
    };
}

/// Push a chain resync to the engine for a stored `FxTarget` - same idea as
/// `spectrum.syncChain` but keyed off the entry's own index instead of
/// `app`'s current cursor.
pub fn syncFxTarget(app: *App, target: undo_mod.FxTarget) void {
    switch (target) {
        .track => |t| if (t < app.session.racks.items.len) app.session.syncTrackChain(t, app.session.racks.items[t]),
        .master => app.session.syncMasterChain(),
        .group => |g| app.session.syncGroupChain(g),
    }
}

/// Snapshot one FX chain's whole unit list (deep copy).
pub fn captureFxRaw(app: *App, target: undo_mod.FxTarget) ?undo_mod.Entry {
    const fx = fxPtrFor(app, target) orelse return null;
    const dup = fx.dupe(app.allocator, app.session.project.sample_rate) catch return null;
    return .{ .fx = .{ .target = target, .fx = dup } };
}

/// Snapshot the FX chain in view, resolving `app`'s current eq_track/
/// eq_group into the concrete target baked into the entry.
pub fn captureFx(app: *App, target: spectrum.EqTarget) ?undo_mod.Entry {
    return captureFxRaw(app, switch (target) {
        .track => .{ .track = app.eq_track },
        .master => .master,
        .group => .{ .group = app.eq_group },
    });
}

/// Push a `captureFx` result only if the edit it preceded actually
/// succeeded; otherwise discard it. For structural edits that can fail
/// after already needing to capture "before" state (e.g. a picker insert
/// that turns out chain-full), so a failed edit doesn't leave a spurious
/// no-op undo step.
pub fn pushFxIfOk(app: *App, entry: ?undo_mod.Entry, ok: bool) void {
    const e = entry orelse return;
    if (ok) {
        push(app, e);
    } else {
        var owned = e;
        owned.deinit(app.allocator);
    }
}

/// Pre-edit wrapper for a structural FX-chain edit (insert/remove/reorder/
/// bypass) - each such edit is its own undo step, so any open param-nudge
/// batch on the same chain is flushed first (closing it as a separate step)
/// rather than folding the structural edit into it.
pub fn recordFx(app: *App, target: spectrum.EqTarget) void {
    flushFxNudge(app);
    push(app, captureFx(app, target));
}

/// Note one nudge of unit `focus`'s param `param` in the chain `target`
/// points at, called right before the caller mutates it. Continues the
/// open batch if it's the same (target, focus, param); otherwise flushes
/// whatever was open and captures a fresh "before" snapshot for the new one.
pub fn noteFxNudge(app: *App, target: spectrum.EqTarget, focus: usize, param: usize) void {
    const t: undo_mod.FxTarget = switch (target) {
        .track => .{ .track = app.eq_track },
        .master => .master,
        .group => .{ .group = app.eq_group },
    };
    flushParamNudge(app);
    if (app.pending_fx_nudge) |p| {
        if (undo_mod.FxTarget.eql(p.target, t) and p.focus == focus and p.param == param) return;
        flushFxNudge(app);
    }
    if (captureFxRaw(app, t)) |entry| {
        app.pending_fx_nudge = .{ .target = t, .focus = focus, .param = param, .before = entry.fx };
    }
}

/// Commit the in-flight FX param-nudge batch (if any) to the undo stack.
/// Call on any focus/param/view change so a batch never silently drops.
pub fn flushFxNudge(app: *App) void {
    const p = app.pending_fx_nudge orelse return;
    app.pending_fx_nudge = null;
    app.dirty = true;
    app.history.push(app.allocator, .{ .fx = p.before });
}

/// The live value of instrument param `id` on `track`, in the encoding
/// `set_track_param_abs` restores (see each instrument's `paramValue`).
/// A control-thread read of the rack's live DSP struct - same
/// race-tolerant convention the editors' own row rendering uses. Null
/// when the track is gone or its instrument has no such param (e.g. the
/// instrument was swapped since the entry was captured - the undo/redo
/// then skips rather than writing a foreign id).
pub fn liveParamValue(app: *App, track: u16, id: u16) ?f32 {
    if (track >= app.session.racks.items.len) return null;
    return switch (app.session.racks.items[track].instrument) {
        .poly_synth => |*s| s.manualParamValue(id),
        .sampler => |*s| s.paramValue(id),
        .soundfont, .acoustic => |*sf| sf.paramValue(id),
        .drum_machine => |*dm| dm.paramValue(id),
        .slicer => |*sl| sl.paramValue(id),
        .clap => null,
        .vst3 => null,
        .empty, .audio => null,
    };
}

fn captureParam(app: *App, track: u16, id: u16) ?undo_mod.ParamNudgeState {
    var state = undo_mod.ParamNudgeState{
        .track = track,
        .id = id,
        .value = liveParamValue(app, track, id) orelse return null,
    };
    switch (app.session.racks.items[track].instrument) {
        .poly_synth => |*s| if (id >= synth_mod.lfo_wave_id_base and id < synth_mod.lfo_wave_id_base + 3) {
            const slot = id - synth_mod.lfo_wave_id_base;
            state.lfo = .{ .points = s.lfo_custom[slot], .count = s.lfo_custom_count[slot] };
        },
        .sampler, .drum_machine, .slicer => if (ws.dsp.pad.affectsTimeRange(id & 0x1f)) {
            var times: [undo_mod.ParamNudgeState.time_ids.len]f32 = undefined;
            for (undo_mod.ParamNudgeState.time_ids, &times) |param, *time|
                time.* = liveParamValue(app, track, (id & ~@as(u16, 0x1f)) | param) orelse return null;
            state.times = times;
        },
        else => {},
    }
    return state;
}

/// A custom wave has no preset id to write back. Set the count last so the
/// previous shape's neighbouring phases cannot clamp the restored points.
fn restoreLfo(app: *App, track: u16, slot: u16, shape: synth_mod.LfoWaveShape) void {
    const engine = app.session.engine;
    const base = synth_mod.lfo_custom_id_base + slot * synth_mod.lfo_custom_ids_per_slot;
    const count_id = base + synth_mod.max_lfo_shape_points * 2;
    const curves = synth_mod.lfo_curve_id_base + slot * synth_mod.max_lfo_shape_points;
    _ = engine.setTrackParam(track, count_id, 0);
    for (shape.points, 0..) |point, i| {
        const index: u16 = @intCast(i);
        _ = engine.setTrackParam(track, base + index * 2, point.phase);
        _ = engine.setTrackParam(track, base + index * 2 + 1, point.value);
        _ = engine.setTrackParam(track, curves + index, point.curve);
    }
    _ = engine.setTrackParam(track, count_id, @floatFromInt(shape.count));
}

/// :bpm-sync sets stretch, warp mode and optionally pitch in one action.
pub fn captureSamplerSync(app: *App, track: u16) ?undo_mod.ParamNudgeState {
    var state = captureParam(app, track, ws.dsp.pad.stretch_id) orelse return null;
    state.sync = .{
        .pitch = liveParamValue(app, track, ws.dsp.pad.pitch_id) orelse return null,
        .warp = liveParamValue(app, track, ws.dsp.pad.warp_method_id) orelse return null,
    };
    return state;
}

/// Note one nudge (`steps`, already signed) of param `id` on `track`,
/// called right BEFORE the caller sends the live `set_track_param` command
/// (so the captured before-value predates the nudge). Continues the open
/// batch if it's the same (track, id); otherwise flushes whatever was open
/// and starts a new one by capturing the param's current absolute value.
pub fn noteParamNudge(app: *App, track: u16, id: u16, steps: i32) void {
    if (steps == 0) return;
    flushFxNudge(app);
    if (app.pending_param_nudge) |p| {
        if (p.track == track and p.id == id) return;
        flushParamNudge(app);
    }
    app.pending_param_nudge = captureParam(app, track, id);
}

/// Record a one-shot absolute param write - a command that sets a value
/// outright (`:bpm-sync`) rather than nudging it - so undo puts the old
/// value back. Flushes any open nudge batch first, same ordering the
/// editors use before any other history push.
pub fn recordParamSet(app: *App, track: u16, id: u16) void {
    push(app, .{ .param_nudge = captureParam(app, track, id) orelse return });
}

/// Commit the in-flight param-nudge batch (if any) to the undo stack,
/// storing the absolute before-value. Opposite steps need not cancel at a
/// clamp, and the audio thread may still have queued steps to apply.
pub fn flushParamNudge(app: *App) void {
    const p = app.pending_param_nudge orelse return;
    app.pending_param_nudge = null;
    app.dirty = true;
    app.history.push(app.allocator, .{ .param_nudge = p });
}

/// Remap or drop the in-flight param/FX nudge batch (if any) after a
/// structural track change - same rule `undo.History.retarget` applies to
/// the stacks, so a batch still open on a track that's about to shift
/// doesn't keep writing into the wrong track once it flushes. Call BEFORE
/// the track change lands (delete/swap), same ordering `retarget` needs.
pub fn retargetPending(app: *App, remap: undo_mod.TrackRemap) void {
    if (app.pending_param_nudge) |*p| {
        if (remap.apply(p.track)) |nt| {
            p.track = nt;
        } else {
            app.pending_param_nudge = null;
        }
    }
    if (app.pending_fx_nudge) |*p| {
        if (remap == .swap) remap.applyFx(&p.before.fx);
        switch (p.target) {
            .track => |t| if (remap.apply(t)) |nt| {
                // `before` embeds its own copy of the target (it's the
                // Entry flushFxNudge will push verbatim) - remap both or
                // the flushed entry still names the old index.
                p.target = .{ .track = nt };
                p.before.target = .{ .track = nt };
            } else {
                p.deinit(app.allocator);
                app.pending_fx_nudge = null;
            },
            else => {},
        }
    }
}

/// Drop an open FX param-nudge batch if it targets group `idx`, and drop
/// every stacked `.fx` entry naming it - the group-delete counterpart to
/// `retargetPending`+`history.retarget`. Call BEFORE `Session.deleteGroup`,
/// same ordering `retargetPending` needs for track deletes, since the
/// slot it frees can be reused by the very next `addGroup` (see
/// `project_code_review_2026_07_11_full_codebase` finding #2).
pub fn dropGroupPending(app: *App, idx: u8) usize {
    if (app.pending_fx_nudge) |*p| {
        if (p.target == .group and p.target.group == idx) {
            p.deinit(app.allocator);
            app.pending_fx_nudge = null;
        } else {
            p.before.fx.clearGroupSidechains(idx);
        }
    }
    return app.history.dropGroup(app.allocator, idx);
}

fn insertBackup(app: *App, s: undo_mod.TrackFullState, at: u16) !void {
    try app.session.mix_automation.ensureUnusedCapacity(app.allocator, s.refs.sends.items.len);
    try app.session.restoreTrack(at, s.name, .{
        // zig fmt: off
        .gain_db = s.gain_db, .pan = s.pan, .muted = s.muted,
        .soloed = s.soloed, .color = s.color, .group = s.group,
        .sends = s.sends,
        // zig fmt: on
    }, s.rack, s.clips);
    app.allocator.free(s.name);
}

fn remapSplit(app: *App, split: *const undo_mod.DrumSplit, undoing: bool) void {
    const first = split.rows[0];
    const kit = split.collapsed(first).?;
    var buf: [ws.dsp.DrumMachine.max_pads]u16 = undefined;
    const rows = split.sortedRows(&buf);
    if (undoing) std.mem.reverse(u16, rows) else app.remapTrackFields(.{ .delete = kit });
    for (rows) |row| {
        const op: undo_mod.TrackRemap = if (undoing) .{ .delete = row } else .{ .insert = row };
        app.remapTrackFields(op);
        if (row != first) app.history.retargetOlder(app.allocator, op);
    }
    if (undoing) app.remapTrackFields(.{ .insert = kit });
    app.cursor = if (undoing) kit else first;
    app.invalidateTrackRow();
    app.exitStaleEditors();
}

pub fn splitDrums(app: *App, track: u16) !u8 {
    if (app.session.racks.items[track].instrument != .drum_machine) return error.NotDrumMachine;
    flushParamNudge(app);
    flushFxNudge(app);
    var original = captureTrackFull(app, track) orelse return error.OutOfMemory;
    errdefer original.deinit(app.allocator);
    const count = try app.session.splitDrumTrack(track);
    var split = undo_mod.DrumSplit{ .original = original, .count = count };
    for (split.rows[0..count], 0..) |*row, i| row.* = track + @as(u16, @intCast(i));
    remapSplit(app, &split, false);
    push(app, .{ .drum_split = split });
    return count;
}

/// A split produces consecutive tracks. Replay any subsequent J/K moves
/// without changing the order of the other tracks.
fn orderSplit(app: *App, split: *const undo_mod.DrumSplit, kit: u16) void {
    const rows = split.rows[0..split.count];
    var order: [ws.engine.max_tracks]u16 = undefined;
    const tracks = order[0..app.session.racks.items.len];
    for (tracks, 0..) |*t, i| t.* = @intCast(i);
    var next: u16 = 0;
    for (tracks, 0..) |*t, i| {
        const wanted = if (std.mem.indexOfScalar(u16, rows, @intCast(i))) |pad|
            kit + @as(u16, @intCast(pad))
        else blk: {
            if (next == kit) next += split.count;
            next += 1;
            break :blk next - 1;
        };
        if (t.* == wanted) continue;
        const j = std.mem.indexOfScalarPos(u16, tracks, i + 1, wanted).?;
        std.mem.swap(u16, t, &tracks[j]);
        app.session.swapTracks(i, j);
    }
}

fn applySplit(app: *App, saved: undo_mod.DrumSplit) ?undo_mod.Entry {
    var split = saved;
    if (split.original) |*s| {
        const first = split.rows[0];
        var buf: [ws.dsp.DrumMachine.max_pads]u16 = undefined;
        const rows = split.sortedRows(&buf);
        for (rows) |row| {
            if (row >= app.session.racks.items.len or app.session.racks.items[row].instrument != .sampler) return null;
        }
        // Insert before deleting so allocation failure cannot leave half a kit.
        // Its sidechains must temporarily count the sampler rows too.
        app.session.retired_racks.ensureUnusedCapacity(app.allocator, rows.len) catch return null;
        for (rows) |*row| {
            if (row.* >= first) row.* += 1;
            const insert = undo_mod.TrackRemap{ .insert = row.* };
            insert.applyFx(&s.rack.fx);
        }
        insertBackup(app, s.*, first) catch return null;
        std.mem.reverse(u16, rows);
        for (rows) |row| app.session.deleteTrack(row) catch unreachable;
        restoreTrackReferences(app, s.track, &s.refs);
        split.original = null;
        remapSplit(app, &split, true);
    } else {
        const kit = split.collapsed(split.rows[0]) orelse return null;
        if (kit >= app.session.racks.items.len or app.session.racks.items[kit].instrument != .drum_machine) return null;
        const dm = &app.session.racks.items[kit].instrument.drum_machine;
        var count: u8 = 0;
        for (dm.pads) |pad| count += @intFromBool(pad != null);
        if (count != split.count) return null;
        var original = captureTrackFull(app, kit) orelse return null;
        _ = app.session.splitDrumTrack(kit) catch {
            original.deinit(app.allocator);
            return null;
        };
        split.original = original;
        orderSplit(app, &split, kit);
        remapSplit(app, &split, false);
    }
    return .{ .drum_split = split };
}

/// Swap `entry`'s state with the live one. On success the entry is
/// consumed and the displaced state is returned for the opposite stack;
/// null means the target no longer accepts it (track gone, kind changed)
/// and the entry was left untouched for the caller to free.
fn applyEntry(app: *App, entry: undo_mod.Entry) ?undo_mod.Entry {
    switch (entry) {
        .melodic => |m| {
            var displaced = (if (m.lane_clips != null) captureNewPhrase(app, m.track) else captureMelodic(app, m.track)) orelse return null;
            if (m.lane_clips) |clips| {
                restoreLane(app, .{ .track = m.track, .clips = clips });
                if (app.session.song_mode) app.session.rebuildSongData();
            }
            restoreMelodic(app, m, &displaced.melodic);
            return displaced;
        },
        .midi_import => |m| {
            var displaced = captureMidiImport(app, m.melodic.track) orelse return null;
            app.session.project.tempo_points.ensureTotalCapacity(app.allocator, m.tempo_points.len) catch {
                var orphan = displaced;
                orphan.deinit(app.allocator);
                return null;
            };
            const pp = &app.session.racks.items[m.melodic.track].pattern_player.?;
            restoreMelodic(app, m.melodic, &displaced.midi_import.melodic);
            pp.setMidiEvents(m.midi_events);
            app.allocator.free(m.midi_events);
            app.session.replaceTempoMapAssumeCapacity(m.tempo_bpm, m.tempo_points);
            app.allocator.free(m.tempo_points);
            return displaced;
        },
        .drum_spread => |d| {
            const displaced = captureDrumSpread(app, d.track) orelse return null;
            const dm = &app.session.racks.items[d.track].instrument.drum_machine;
            for (&dm.pads, d.pads) |*slot, saved| {
                const values = saved orelse continue;
                const sampler = if (slot.*) |*s| s else continue;
                while (!sampler.pad_lock.tryLock()) std.atomic.spinLoopHint();
                defer sampler.pad_lock.unlock();
                for (undo_mod.DrumSpreadState.ids, values) |id, v| sampler.setParamAbsolute(id, v);
            }
            return displaced;
        },
        .drum => |d| {
            var displaced = captureDrum(app, d.track) orelse return null;
            const dm = &app.session.racks.items[d.track].instrument.drum_machine;
            // `d` is being consumed here (see this function's doc comment):
            // free the live bank's current slices, then transfer ownership
            // of `d`'s own (already deep-copied by captureDrum) slices
            // directly into `dm.variants` - no further dupe needed for the
            // bank itself. `applyVariant` dupes the active slot again to
            // build the live `dm.midi`, so `d`'s copy stays intact as the
            // bank's own.
            for (dm.variants[0..dm.variant_count]) |*slot| ws.dsp.DrumMachine.freeMidi(app.allocator, &slot.midi);
            dm.variants = d.variants;
            dm.variant_count = d.variant_count;
            dm.variant = @min(d.variant, d.variant_count - 1);
            dm.applyVariant(dm.variants[dm.variant]);
            // The edit setter would clear loops longer than the active variant.
            dm.pad_len = d.pad_len;
            restoreStamp(app, d.track, d.stamp, &displaced.drum.stamp);
            step_grid.clampToGrid(&app.drum_cursor[1], app.drum_grid.ticks(), dm.step_count);
            return displaced;
        },
        .slicer => |d| {
            var displaced = captureSlicer(app, d.track) orelse return null;
            const sl = &app.session.racks.items[d.track].instrument.slicer;
            // Restore the chop layout under the sample lock (processBlock
            // holds it for the whole block), re-pointing every slice at the
            // CURRENT buffer - captured `samples` aliases may predate a
            // :load in the slicer view (see SlicerState's doc comment).
            while (!sl.sample_lock.tryLock()) std.atomic.spinLoopHint();
            sl.slice_count = d.slice_count;
            sl.slices = d.slices;
            if (d.choke_group) |groups| {
                displaced.slicer.choke_group = sl.choke_group;
                sl.choke_group = groups;
            }
            for (&sl.slices) |*p| p.samples = sl.samples;
            sl.sample_lock.unlock();
            // Same ownership transfer the `.drum` arm above documents: `d` is
            // consumed here, so the live bank's rows are freed and `d`'s
            // already-deep-copied rows become the bank's own.
            for (sl.variants[0..sl.variant_count]) |*slot| ws.dsp.Slicer.freeMidi(app.allocator, &slot.midi);
            sl.variants = d.variants;
            sl.variant_count = d.variant_count;
            sl.variant = @min(d.variant, d.variant_count - 1);
            sl.applyVariant(sl.variants[sl.variant]);
            sl.slice_len = d.slice_len;
            restoreStamp(app, d.track, d.stamp, &displaced.slicer.stamp);
            sl.resetAll(); // ringing tails would finish through relocated slices
            app.slicer_cursor[0] = @min(app.slicer_cursor[0], sl.slice_count -| 1);
            step_grid.clampToGrid(&app.slicer_cursor[1], app.slicer_grid.ticks(), sl.step_count);
            return displaced;
        },
        .lane => |l| {
            const displaced = captureLane(app, l.track) orelse return null;
            restoreLane(app, l);
            if (app.session.song_mode) app.session.rebuildSongData();
            return displaced;
        },
        .lanes => |ml| {
            // Capture every lane the entry names BEFORE restoring any of
            // them, or the displaced entry (what redo replays) would
            // describe lanes this apply has already overwritten. Bailing on
            // OOM leaves the entry untouched on its stack, same as every
            // other `orelse return null` here.
            const tracks = app.allocator.alloc(u16, ml.lanes.items.len) catch return null;
            defer app.allocator.free(tracks);
            for (ml.lanes.items, tracks) |l, *t| t.* = l.track;
            const displaced = captureLanesOf(app, tracks) orelse return null;
            app.session.project.sections.ensureTotalCapacity(app.allocator, ml.sections.len) catch {
                var orphan = displaced;
                orphan.deinit(app.allocator);
                return null;
            };
            for (ml.lanes.items) |l| restoreLane(app, l);
            var owned = ml.lanes;
            owned.deinit(app.allocator);
            restoreSections(app, ml.sections);
            if (app.session.song_mode) app.session.rebuildSongData();
            return displaced;
        },
        .modulation => |m| {
            const displaced = captureModulation(app);
            app.session.project.controllers = m.controllers;
            app.session.project.cc_bindings = m.bindings;
            app.session.syncModulation();
            return displaced;
        },
        .routing => |r| {
            if (r.track >= app.session.project.tracks.items.len) return null;
            const displaced = captureRouting(app, r.track);
            if (r.group != displaced.routing.group) {
                app.session.assignTrackGroup(r.track, r.group);
                app.invalidateTrackRow();
            }
            // Keep the stored linear levels exact and don't write automation on undo.
            app.session.project.tracks.items[r.track].sends = r.sends;
            app.session.pushTrackSends(r.track);
            return displaced;
        },
        .rename => |r| {
            const displaced = replaceName(app, r.target, r.name) orelse return null;
            app.allocator.free(r.name);
            return displaced;
        },
        .macro_name => |m| {
            if (m.track >= app.session.racks.items.len) return null;
            const inst = &app.session.racks.items[m.track].instrument;
            if (inst.* != .poly_synth) return null;
            var displaced = entry;
            std.mem.swap(synth_mod.MacroLabel, &inst.poly_synth.macro_labels[m.slot], &displaced.macro_name.label);
            return displaced;
        },
        .clip_name => |r| {
            if (r.track >= app.session.racks.items.len) return null;
            const name = ws.dsp.pad.trimmedName(&r.name);
            switch (app.session.racks.items[r.track].instrument) {
                inline .sampler, .slicer => |*s| {
                    if (r.pad != null) return null;
                    const displaced = clipName(r.track, null, s.clipName());
                    s.rename(name);
                    return displaced;
                },
                .drum_machine => |*dm| {
                    const pad = &(dm.pads[r.pad orelse return null] orelse return null);
                    const displaced = clipName(r.track, r.pad, pad.clipName());
                    pad.rename(name);
                    return displaced;
                },
                else => return null,
            }
        },
        .loop => |loop| {
            const displaced = captureLoop(app);
            const p = &app.session.project;
            p.loop_enabled = loop.enabled;
            p.loop_start_bar = loop.start;
            p.loop_end_bar = loop.end;
            app.arr_loop_start_pending = loop.start_pending;
            app.session.syncLoop();
            return displaced;
        },
        .tempo => {
            var displaced = entry;
            const p = &app.session.project;
            std.mem.swap(f64, &p.tempo_bpm, &displaced.tempo.bpm);
            std.mem.swap(@TypeOf(p.tempo_points), &p.tempo_points, &displaced.tempo.points);
            app.session.syncTempoMap();
            return displaced;
        },
        .meter => {
            var displaced = entry;
            const p = &app.session.project;
            std.mem.swap(u8, &p.beats_per_bar, &displaced.meter.numerator);
            std.mem.swap(u8, &p.meter_denominator, &displaced.meter.denominator);
            std.mem.swap(@TypeOf(p.meter_points), &p.meter_points, &displaced.meter.points);
            _ = app.session.engine.send(.{ .set_time_signature = p.beats_per_bar });
            _ = app.session.engine.send(.{ .set_meter_denominator = p.meter_denominator });
            _ = app.session.engine.send(.reset_meter_map);
            for (p.meter_points.items) |point| _ = app.session.engine.send(.{ .set_meter_point = point });
            app.session.syncLoop();
            if (app.session.song_mode) app.session.rebuildSongData();
            return displaced;
        },
        .tuning => |t| {
            const displaced = app.session.project.tuning;
            app.session.setTuning(t);
            return .{ .tuning = displaced };
        },
        .scale => |scale| {
            const displaced = app.session.project.scale;
            app.session.project.scale = scale;
            return .{ .scale = displaced };
        },
        .sections => |s| {
            const displaced = dupeSections(app) orelse return null;
            app.session.project.sections.ensureTotalCapacity(app.allocator, s.len) catch {
                for (displaced) |section| app.allocator.free(section.name);
                app.allocator.free(displaced);
                return null;
            };
            restoreSections(app, s);
            return .{ .sections = displaced };
        },
        .fx => |f| {
            const displaced = captureFxRaw(app, f.target) orelse return null;
            const fx = fxPtrFor(app, f.target).?; // captureFxRaw above already resolved it
            // Install the snapshot and push it to the audio thread BEFORE
            // freeing the displaced units: the engine's chain still holds
            // device pointers into them until the resync lands (same
            // sync-then-free rule fx_editor.zig's removeFocused documents).
            const old = fx.*;
            fx.* = f.fx;
            app.fx_focus = if (fx.units.items.len == 0) 0 else @min(app.fx_focus, fx.units.items.len - 1);
            app.fx_param = 0;
            syncFxTarget(app, f.target);
            app.session.retireFxChain(old);
            return displaced;
        },
        .param_nudge => |p| {
            // Read the value being displaced (for the opposite stack) on
            // the control thread, then restore the stored one through the
            // audio thread's own event path - absolute, so it lands exactly
            // regardless of clamps or enum/toggle params (see
            // ParamNudgeState). liveParamValue doubles as the target check:
            // null (track gone, instrument swapped) skips the entry.
            const displaced = (if (p.sync != null) captureSamplerSync(app, p.track) else captureParam(app, p.track, p.id)) orelse return null;
            if (p.lfo) |shape| {
                restoreLfo(app, p.track, p.id - synth_mod.lfo_wave_id_base, shape);
            } else _ = app.session.engine.setTrackParam(p.track, p.id, p.value);
            if (p.sync) |sync| {
                _ = app.session.engine.setTrackParam(p.track, ws.dsp.pad.warp_method_id, sync.warp);
                _ = app.session.engine.setTrackParam(p.track, ws.dsp.pad.pitch_id, sync.pitch);
            }
            if (p.times) |times| {
                // Restore the duration first, then the times it can constrain.
                const base = p.id & ~@as(u16, 0x1f);
                for (undo_mod.ParamNudgeState.time_ids, times) |param, time| {
                    if (base | param != p.id) _ = app.session.engine.setTrackParam(p.track, base | param, time);
                }
            }
            return .{ .param_nudge = displaced };
        },
        .sample_bank => |s| {
            if (s.track >= app.session.racks.items.len) return null;
            const sf = switch (app.session.racks.items[s.track].instrument) {
                .soundfont, .acoustic => |*player| player,
                else => return null,
            };
            return .{ .sample_bank = .{ .track = s.track, .bank = sf.replaceBank(s.bank) } };
        },
        .wavetable => |w| {
            if (w.track >= app.session.racks.items.len) return null;
            const inst = &app.session.racks.items[w.track].instrument;
            if (inst.* != .poly_synth) return null;
            var displaced = w;
            inst.poly_synth.swapWavetable(w.slot, &displaced.table, &displaced.bundled);
            return .{ .wavetable = displaced };
        },
        .mod_target => |m| {
            if (m.track >= app.session.racks.items.len) return null;
            const synth = switch (app.session.racks.items[m.track].instrument) {
                .poly_synth => |*s| s,
                else => return null,
            };
            if (m.row >= synth.mod_matrix.len) return null;
            const row = synth.mod_matrix[m.row];
            const displaced: ws.Rack.ModTarget = .{ .instance_id = row.fx_instance_id, .param_id = row.dest };
            _ = app.session.engine.send(.{ .set_track_mod_target = .{
                .track = m.track,
                .row = m.row,
                .id = m.target.param_id,
                .instance_id = m.target.instance_id,
            } });
            return .{ .mod_target = .{ .track = m.track, .row = m.row, .target = displaced } };
        },
        .swing => |s| {
            const displaced = swingValue(app, s.track) orelse return null;
            const rack = app.session.racks.items[s.track];
            switch (rack.instrument) {
                .drum_machine => |*dm| dm.swing.store(s.value, .monotonic),
                .slicer => |*sl| sl.swing.store(s.value, .monotonic),
                else => if (rack.pattern_player) |*pp| pp.swing.store(s.value, .monotonic) else return null,
            }
            return .{ .swing = .{ .track = s.track, .value = displaced } };
        },
        .mixer => |m| {
            const displaced: f32 = switch (m.target) {
                .track => |track| blk: {
                    if (track >= app.session.project.tracks.items.len) return null;
                    const t = app.session.project.tracks.items[track];
                    const old = switch (m.field) {
                        .gain => t.gain_db,
                        .pan => t.pan,
                    };
                    switch (m.field) {
                        .gain => app.apiSetTrackGainDb(track, m.value),
                        .pan => app.apiSetTrackPan(track, m.value),
                    }
                    break :blk old;
                },
                .group => |group| blk: {
                    if (m.field != .gain or group >= ws.engine.max_groups or app.session.groups[group] == null) return null;
                    const old = app.session.groups[group].?.gain_db;
                    app.session.setGroupGain(group, m.value);
                    break :blk old;
                },
            };
            return .{ .mixer = .{ .target = m.target, .field = m.field, .value = displaced } };
        },
        .drum_split => |d| return applySplit(app, d),
        .track_insert => |s| {
            var refs = s.refs;
            insertBackup(app, s, s.track) catch return null;
            restoreTrackReferences(app, s.track, &refs);
            const remap: undo_mod.TrackRemap = .{ .insert = s.track };
            app.remapTrackFields(remap);
            retargetPending(app, remap);
            app.history.retargetOlder(app.allocator, remap);
            app.cursor = s.track;
            app.invalidateTrackRow();
            app.emitEvent(.{ .TrackAdd = .{ .track = s.track + 1 } });
            return .{ .track_delete = s.track };
        },
        .track_delete => |idx| {
            if (idx >= app.session.racks.items.len) return null;
            var state = captureTrackFull(app, idx) orelse return null;
            app.session.deleteTrack(idx) catch {
                state.deinit(app.allocator);
                return null;
            };
            const remap: undo_mod.TrackRemap = .{ .delete = idx };
            app.remapTrackFields(remap);
            retargetPending(app, remap);
            app.history.retargetOlder(app.allocator, remap);
            const last = app.session.project.tracks.items.len - 1;
            app.cursor = @min(app.cursor, last);
            app.invalidateTrackRow();
            app.exitStaleEditors();
            app.emitEvent(.{ .TrackDel = .{ .track = idx + 1 } });
            return .{ .track_insert = state };
        },
        .track_kind_swap => |state| {
            const displaced = captureTrackKindSwap(app, state.track) orelse return null;
            app.session.restoreRackAt(state.track, state.rack, state.clips) catch {
                var d = displaced;
                d.deinit(app.allocator);
                return null;
            };
            app.exitStaleEditors();
            return displaced;
        },
    }
}

/// Shared body of doUndo/doRedo: pop an entry off the requested stack,
/// apply it, and either park the displaced entry on the opposite stack or
/// discard the entry with a "gone" status if its target no longer exists.
/// `is_undo` is comptime so each direction still compiles to its own
/// straight-line code (same pop/park calls and status wording as the two
/// functions had separately, just written once).
fn applyAndPark(app: *App, comptime is_undo: bool) void {
    var entry = (if (is_undo) app.history.popUndo() else app.history.popRedo()) orelse {
        app.setStatus(if (is_undo) "nothing to undo" else "nothing to redo", .{});
        return;
    };
    const what = entry.label();
    if (applyEntry(app, entry)) |displaced| {
        if (is_undo) app.history.parkRedo(app.allocator, displaced) else app.history.parkUndo(app.allocator, displaced);
        app.dirty = true;
        if (is_undo)
            app.setStatus("undid {s} edit ({d} left)", .{ what, app.history.undo_stack.items.len })
        else
            app.setStatus("redid {s} edit", .{what});
    } else if (entry == .track_insert or (entry == .track_delete and entry.track_delete < app.session.racks.items.len and app.session.racks.items.len > 1)) {
        // A failed restore or snapshot left the layout unchanged. Older
        // structural entries need this step to succeed before they can run.
        if (is_undo) app.history.parkUndo(app.allocator, entry) else app.history.parkRedo(app.allocator, entry);
        app.setStatus("{s} failed: track unchanged, try again", .{if (is_undo) "undo" else "redo"});
    } else {
        entry.deinit(app.allocator);
        app.setStatus(if (is_undo) "undo target is gone - skipped" else "redo target is gone - skipped", .{});
    }
}

pub fn doUndo(app: *App) void {
    // A still-open coalescing batch (param nudge / FX nudge) hasn't reached
    // the undo stack yet - flush it first so `u` right after nudging (with
    // no intervening cursor move) undoes the edit just made, not an older
    // one.
    flushParamNudge(app);
    flushFxNudge(app);
    applyAndPark(app, true);
}

pub fn doRedo(app: *App) void {
    // A nudge since the last undo has already started a new edit.
    flushParamNudge(app);
    flushFxNudge(app);
    applyAndPark(app, false);
}
