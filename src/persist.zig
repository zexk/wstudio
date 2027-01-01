//! Project save / load.
//!
//! Serialises the live Session into a *.wsj container (see FORMAT.md). The
//! snapshot types are pure data - no pointers, no atomics, no heap slices
//! matching the live structs.
//!
//! Round-trip guarantees:
//!   - All 38 PolySynth params + piano-roll notes + loop length
//!   - Drum pattern notes + timing grid + per-pad sampler params
//!   - Per-track gain / pan / mute / solo + project tempo
//!   - FX: gate, compressor, multiband compressor (incl. OTT style), limiter,
//!     transient shaper, EQ, filter, utility, stereo width, auto-pan/tremolo,
//!     saturator, crusher,
//!     chorus, phaser, flanger, tape, frequency shifter, delay, reverb
//!   - Rack labels
//!   - User-loaded sample audio (drum pads + sampler clips), exported as mono
//!     FLAC into the .wsj's own audio cache section
//!
//! The snapshot itself is written by `persist/bin.zig`; this file only
//! builds and consumes the snapshot structs.

const std = @import("std");
const Session = @import("session.zig").Session;
const wav = @import("core/wav.zig");
const types = @import("core/types.zig");
const theory = @import("theory.zig");
const project_mod = @import("project.zig");
const Project = project_mod.Project;
const track_color_count = project_mod.track_color_count;
const ws_arrangement = @import("arrangement.zig");
const time_grid = @import("time_grid.zig");
const rack_mod = @import("rack.zig");
const Rack = rack_mod.Rack;
const Fx = rack_mod.Fx;
const engine_mod = @import("audio/engine.zig");
const Engine = engine_mod.Engine;
const Transport = @import("transport.zig").Transport;
const synth_mod = @import("dsp/synth.zig");
const PolySynth = synth_mod.PolySynth;
const wavetable_mod = @import("dsp/wavetable.zig");
const pattern_mod = @import("dsp/pattern.zig");
const PatternPlayer = pattern_mod.PatternPlayer;
const DrumMachine = @import("dsp/drum_sampler.zig").DrumMachine;
const drum_kit = @import("dsp/drum_kit.zig");
const pad_mod = @import("dsp/pad.zig");
const Pad = pad_mod.Pad;
const lfo_mod = @import("dsp/lfo.zig");
const Sampler = @import("dsp/sampler.zig").Sampler;
const Slicer = @import("dsp/slicer.zig").Slicer;
const SoundfontPlayer = @import("dsp/soundfont_player.zig").SoundfontPlayer;
const soundfont_mod = @import("dsp/soundfont.zig");
const Compressor = @import("dsp/compressor.zig").Compressor;
const multiband_comp_mod = @import("dsp/multiband_comp.zig");
const Reverb = @import("dsp/reverb.zig").Reverb;
const eq_mod = @import("dsp/eq.zig");
const Gate = @import("dsp/gate.zig").Gate;
const Saturator = @import("dsp/saturator.zig").Saturator;
const Crusher = @import("dsp/crusher.zig").Crusher;
const Phaser = @import("dsp/phaser.zig").Phaser;
const dsp = @import("dsp/device.zig");
const automation_mod = @import("dsp/automation.zig");
const tuning_mod = @import("dsp/tuning.zig");
const AutomationPoint = automation_mod.AutomationPoint;

const persist_types = @import("persist/types.zig");
const persist_bin = @import("persist/bin.zig");
const persist_save = @import("persist/save.zig");
const persist_load = @import("persist/load.zig");

// Snapshot types, save path, and load path all live in their own files now -
// re-exported here under their original names so every external
// persist.save(...)/persist.load(...)/persist.Snapshot-style caller, and
// every test below, keeps compiling unchanged.
pub const file_version = persist_types.file_version;
pub const bundle_magic = persist_types.bundle_magic;
pub const AutomationPointSnap = persist_types.AutomationPointSnap;
pub const SynthSnap = persist_types.SynthSnap;
pub const PadSnap = persist_types.PadSnap;
pub const DrumNoteSnap = persist_types.DrumNoteSnap;
pub const VariantSnap = persist_types.VariantSnap;
pub const DrumSnap = persist_types.DrumSnap;
pub const GateSnap = persist_types.GateSnap;
pub const SatSnap = persist_types.SatSnap;
pub const CrushSnap = persist_types.CrushSnap;
pub const PhaserSnap = persist_types.PhaserSnap;
pub const FxUnitSnap = persist_types.FxUnitSnap;
pub const RackSnap = persist_types.RackSnap;
pub const TrackSnap = persist_types.TrackSnap;
pub const GroupSnap = persist_types.GroupSnap;
pub const Snapshot = persist_types.Snapshot;
pub const save = persist_save.save;
pub const saveBytes = persist_save.saveBytes;
pub const chainToSnap = persist_save.chainToSnap;
pub const clipToSnap = persist_save.clipToSnap;
pub const synthToSnap = persist_save.synthToSnap;
pub const applySnapToDevice = persist_load.applySnapToDevice;
pub const load = persist_load.load;
pub const LoadDetails = persist_load.LoadDetails;
pub const loadWithDetails = persist_load.loadWithDetails;
pub const loadBytes = persist_load.loadBytes;
pub const isProjectFile = persist_load.isProjectFile;
pub const convert = @import("persist/convert.zig");
pub const buildSession = persist_load.buildSession;
pub const clipFromSnap = persist_load.clipFromSnap;
pub const automationFromSnap = persist_load.automationFromSnap;
pub const applyPadSnap = persist_load.applyPadSnap;
pub const sanitizeNote = persist_load.sanitizeNote;
pub const applyToSynth = persist_load.applyToSynth;
pub const applyLfoCustomSnap = persist_load.applyLfoCustomSnap;
pub const applyFxChain = persist_load.applyFxChain;
pub const applySynthPatch = persist_load.applySynthPatch;
pub const applySynthPreset = persist_load.applySynthPreset;

// ---------------------------------------------------------------------------
// Tests - in-memory round-trip (no file I/O; std.Io not needed)
// ---------------------------------------------------------------------------

test "snapshot types: encode/decode round-trip preserves synth params, notes, drum pattern, tempo" {
    const testing = std.testing;
    const aa = testing.allocator;

    const drum_notes = [_]DrumNoteSnap{.{ .pad = 0, .step = 5 }};

    const snap_in: Snapshot = .{
        .tempo_bpm = 140.0,
        .tempo_points = &.{.{ .beat = 8, .bpm = 90, .ramp_to_next = true }},
        .meter_denominator = 8,
        .meter_points = &.{.{ .beat = 12, .numerator = 7, .denominator = 8 }},
        .scale = .{ .root = 9, .kind = .minor },
        .sample_rate = 48_000,
        .tracks = &.{
            .{ .name = "lead", .gain_db = -2.5 },
            .{ .name = "drums" },
        },
        .racks = &.{
            .{
                .label = "supersaw",
                .content = .{ .poly_synth = .{
                    .gain = 0.77,
                    .filter_cutoff = 3_000.0,
                    .voice_mode = .mono,
                    .warp_mode = .mirror,
                    .warp_amount = 0.65,
                    .osc_b_warp_mode = .sync,
                    .osc_b_warp_amount = 0.35,
                    .pattern = .{
                        .notes = &.{.{ .pitch = 69, .start_beat = 0.0, .duration_beat = 1.0, .velocity = 0.9 }},
                        .length_beats = 8.0,
                    },
                } },
            },
            .{
                .label = "drums",
                .content = .{ .drum_machine = .{ .variants = &.{.{ .step_count = 16, .notes = &drum_notes }} } },
            },
        },
    };

    var buf: std.Io.Writer.Allocating = .init(aa);
    defer buf.deinit();
    try persist_bin.encode(&buf.writer, snap_in);

    var arena: std.heap.ArenaAllocator = .init(aa);
    defer arena.deinit();
    const decoded = try persist_bin.decode(Snapshot, arena.allocator(), buf.written());
    const snap_out = &decoded;

    try testing.expectApproxEqAbs(@as(f64, 140.0), snap_out.tempo_bpm, 0.001);
    try testing.expectEqual(@as(f64, 8), snap_out.tempo_points[0].beat);
    try testing.expect(snap_out.tempo_points[0].ramp_to_next);
    try testing.expectEqual(@as(u8, 8), snap_out.meter_denominator);
    try testing.expectEqual(@as(u8, 7), snap_out.meter_points[0].numerator);
    try testing.expectEqual(@as(u4, 9), snap_out.scale.?.root);
    try testing.expectEqual(theory.ScaleType.minor, snap_out.scale.?.kind);
    try testing.expectEqual(@as(usize, 2), snap_out.tracks.len);
    try testing.expectEqualStrings("lead", snap_out.tracks[0].name);
    try testing.expectApproxEqAbs(@as(f32, -2.5), snap_out.tracks[0].gain_db, 1e-4);

    const sr = snap_out.racks[0].content.poly_synth;
    try testing.expectApproxEqAbs(@as(f32, 0.77), sr.gain, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 3_000.0), sr.filter_cutoff, 1.0);
    try testing.expectEqual(synth_mod.VoiceMode.mono, sr.voice_mode);
    try testing.expectEqual(synth_mod.WarpMode.mirror, sr.warp_mode);
    try testing.expectApproxEqAbs(@as(f32, 0.65), sr.warp_amount, 1e-4);
    try testing.expectEqual(synth_mod.WarpMode.sync, sr.osc_b_warp_mode);
    try testing.expectApproxEqAbs(@as(f32, 0.35), sr.osc_b_warp_amount, 1e-4);
    try testing.expectEqual(@as(usize, 1), sr.pattern.notes.len);
    try testing.expectEqual(@as(u8, 69), sr.pattern.notes[0].pitch);
    try testing.expectApproxEqAbs(@as(f64, 8.0), sr.pattern.length_beats, 1e-9);
    try testing.expectEqualStrings("supersaw", snap_out.racks[0].label);

    const dr = snap_out.racks[1].content.drum_machine;
    try testing.expectEqual(@as(u16, 16), dr.variants[0].step_count);
    try testing.expectEqual(@as(usize, 1), dr.variants[0].notes.len);
    try testing.expectEqual(@as(u8, 0), dr.variants[0].notes[0].pad);
    try testing.expectEqual(@as(u16, 5), dr.variants[0].notes[0].step);
}

test "buildSession: constructs valid Session from snapshot" {
    const testing = std.testing;

    var pads_snap = [_]PadSnap{.{}} ** DrumMachine.max_pads;
    pads_snap[0] = .{ .used = true, .pitch_semitones = 7.0, .reverse = true, .end_norm = 0.5 };

    const snap: Snapshot = .{
        .tempo_bpm = 140.0,
        .tempo_points = &.{.{ .beat = 4, .bpm = 100 }},
        .meter_denominator = 8,
        .meter_points = &.{.{ .beat = 6, .numerator = 5, .denominator = 8 }},
        .sample_rate = 48_000,
        .tracks = &.{
            .{ .name = "lead" },
            .{ .name = "drums" },
        },
        .racks = &.{
            .{
                .label = "supersaw+comp",
                .content = .{ .poly_synth = .{
                    .gain = 0.77,
                    .filter_cutoff = 3_000.0,
                    .voice_mode = .mono,
                    .pattern = .{
                        .notes = &.{.{ .pitch = 69, .start_beat = 0.0, .duration_beat = 1.0, .velocity = 0.9 }},
                        .length_beats = 8.0,
                    },
                } },
            },
            .{
                .label = "drums",
                .content = .{ .drum_machine = .{
                    .variants = &.{.{ .step_count = 16, .notes = &.{.{ .pad = 0, .step = 5 }} }},
                    .pads = &pads_snap,
                } },
            },
        },
    };

    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    try testing.expectApproxEqAbs(@as(f64, 140.0), session.project.tempo_bpm, 0.001);
    try testing.expectEqual(@as(f64, 4), session.project.tempo_points.items[0].beat);
    try testing.expectEqual(@as(u8, 8), session.engine.transport.time_signature.beat_unit);
    try testing.expectEqual(@as(u8, 5), session.engine.transport.meter_points[0].numerator);
    try testing.expectEqual(@as(usize, 2), session.project.tracks.items.len);
    try testing.expectEqual(@as(usize, 2), session.racks.items.len);

    try testing.expectEqualStrings("supersaw+comp", session.racks.items[0].label);
    try testing.expect(session.racks.items[0].owned_label);

    const s = &session.racks.items[0].instrument.poly_synth;
    try testing.expectApproxEqAbs(@as(f32, 0.77), s.gain, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 3_000.0), s.filter_cutoff, 1.0);
    try testing.expectEqual(synth_mod.VoiceMode.mono, s.voice_mode);

    const pp = &session.racks.items[0].pattern_player.?;
    try testing.expectEqual(@as(u16, 1), pp.note_count);
    try testing.expectEqual(@as(u7, 69), pp.notes[0].pitch);
    try testing.expectApproxEqAbs(@as(f64, 8.0), pp.length_beats, 1e-9);

    const dm = &session.racks.items[1].instrument.drum_machine;
    try testing.expect(dm.stepActive(0, 40));
    try testing.expect(!dm.stepActive(0, 0));
    try testing.expectApproxEqAbs(@as(f32, 7.0), dm.pads[0].?.pad.pitch_semitones, 1e-4);
    try testing.expect(dm.pads[0].?.pad.reverse);
    try testing.expectApproxEqAbs(@as(f32, 0.5), dm.pads[0].?.pad.end_norm, 1e-4);
}

test "buildSession: a loaded session's armed array is as long as its racks" {
    const testing = std.testing;

    const snap: Snapshot = .{
        .sample_rate = 48_000,
        .tracks = &.{ .{ .name = "lead" }, .{ .name = "bass" }, .{ .name = "drums" } },
        .racks = &.{
            .{ .label = "lead", .content = .empty },
            .{ .label = "bass", .content = .empty },
            .{ .label = "drums", .content = .empty },
        },
    };

    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    // `armed` is positional and parallel to `racks`. It used to come back
    // empty from a load, which made `toggleArm` a silent no-op on every
    // opened project and panicked the first track insert or delete.
    try testing.expectEqual(session.racks.items.len, session.armed.items.len);
    for (session.armed.items) |a| try testing.expect(!a);

    session.toggleArm(2);
    try testing.expect(session.isArmed(2));

    _ = try session.addTrack("added");
    try testing.expectEqual(session.racks.items.len, session.armed.items.len);
    try testing.expect(session.isArmed(2));

    try session.deleteTrack(0);
    try testing.expectEqual(session.racks.items.len, session.armed.items.len);
    try testing.expect(session.isArmed(1));
}

test "buildSession: v10 fx_chain keeps user order, duplicates, and bypass" {
    const testing = std.testing;

    // Reverb *before* the comp (impossible in the old rack), two saturators,
    // and a bypassed crusher in the middle.
    const snap: Snapshot = .{
        .sample_rate = 48_000,
        .tracks = &.{.{ .name = "lead" }},
        .racks = &.{.{ .label = "lead", .content = .empty }},
        .master_fx_chain = &.{
            .{ .content = .{ .reverb = .{ .mix = 0.6, .room = 0.9, .damp = 0.1 } } },
            .{ .content = .{ .sat = .{ .drive_db = 6.0, .out_db = 0.0, .mix = 1.0 } } },
            .{ .bypassed = true, .content = .{ .crush = .{} } },
            .{ .content = .{ .sat = .{ .drive_db = 24.0, .out_db = -3.0, .mix = 0.5 } } },
            .{ .content = .{ .comp = .{} } },
        },
    };

    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    const units = session.master_fx.units.items;
    try testing.expectEqual(@as(usize, 5), units.len);
    try testing.expectApproxEqAbs(@as(f32, 0.6), units[0].payload.reverb.mix, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 6.0), units[1].payload.sat.drive_db, 1e-4);
    try testing.expect(units[2].bypassed);
    try testing.expectApproxEqAbs(@as(f32, 24.0), units[3].payload.sat.drive_db, 1e-4);
    // Missing params field (.comp) loads with defaults.
    try testing.expectApproxEqAbs(@as(f32, -18.0), units[4].payload.comp.threshold_db, 1e-4);
    // The bypassed crusher stays in chain() - it fades itself out rather
    // than leaving the device list - so all 5 reach the engine.
    try testing.expectEqual(@as(usize, 5), session.engine.master_chain.slice().len);
}

// zig fmt: off
test "buildSession: sidechain source loads, clamps, and reaches the engine's routing" {
    const testing = std.testing;
    const snap: Snapshot = .{
        .sample_rate = 48_000,
        .tracks = &.{.{ .name = "bass" }},
        .racks = &.{.{
            .label = "bass", .content = .empty,
            .fx_chain = &.{
                .{ .content = .{ .sidechain = .{ .sidechain_source = 3 } } },
            },
        }},
    };
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();
    try testing.expectEqual(@as(u16, 3), session.racks.items[0].fx.units.items[0].payload.sidechain.sidechain_source.?.track);
    try testing.expectEqual(@as(u16, 3), session.engine.track_sidechain[0][0].?.track); // no instrument -> Sidechain is slot 0

    // A hand-edited out-of-range value clamps to the last valid track index.
    const snap2: Snapshot = .{
        .sample_rate = 48_000,
        .tracks = &.{.{ .name = "bass" }},
        .racks = &.{.{
            .label = "bass", .content = .empty,
            .fx_chain = &.{
                .{ .content = .{ .sidechain = .{ .sidechain_source = 65_000 } } },
            },
        }},
    };
    var session2 = try buildSession(testing.allocator, &snap2);
    defer session2.deinit();
    try testing.expectEqual(@as(u16, engine_mod.max_tracks - 1), session2.racks.items[0].fx.units.items[0].payload.sidechain.sidechain_source.?.track);
}

test "buildSession: sidechain pad loads, clamps, and combines with sidechain_source" {
    const testing = std.testing;
    const snap: Snapshot = .{
        .sample_rate = 48_000,
        .tracks = &.{.{ .name = "bass" }},
        .racks = &.{.{
            .label = "bass", .content = .empty,
            .fx_chain = &.{
                .{ .content = .{ .sidechain = .{ .sidechain_source = 3, .sidechain_pad = 200 } } },
            },
        }},
    };
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();
    const sc = session.racks.items[0].fx.units.items[0].payload.sidechain.sidechain_source.?;
    try testing.expectEqual(@as(u16, 3), sc.track);
    // A hand-edited out-of-range pad clamps to the last valid pad index.
    try testing.expectEqual(@as(u8, DrumMachine.max_pads - 1), sc.pad.?);
}
// zig fmt: on

fn testRoundTrip(session: *Session, path: []const u8) !Session {
    const testing = std.testing;
    try save(testing.allocator, session, testing.io, path);
    return load(testing.allocator, testing.io, path);
}

const TestProjectPath = struct {
    tmp: std.testing.TmpDir,
    buf: [64]u8 = undefined,
    // zig fmt: off
    fn init() TestProjectPath { return .{ .tmp = std.testing.tmpDir(.{}) }; }
    fn deinit(self: *TestProjectPath) void { self.tmp.cleanup(); }
    fn get(self: *TestProjectPath) ![]const u8 { return std.fmt.bufPrint(&self.buf, ".zig-cache/tmp/{s}/proj.wsj", .{&self.tmp.sub_path}); }
    fn getNamed(self: *TestProjectPath, name: []const u8) ![]const u8 { return std.fmt.bufPrint(&self.buf, ".zig-cache/tmp/{s}/{s}", .{ &self.tmp.sub_path, name }); }
    // zig fmt: on
};

test "save/load round-trip persists sidechain source" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("sidechain.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const unit = try session.racks.items[0].fx.insert(testing.allocator, 0, .sidechain, session.project.sample_rate);
    unit.payload.sidechain.sidechain_source = .{ .track = 7, .pad = 2 };
    unit.payload.sidechain.mix = 0.6;
    unit.payload.sidechain.threshold_db = -25;
    unit.payload.sidechain.attack_ms = 3;
    unit.payload.sidechain.release_ms = 210;

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    const duck = loaded.racks.items[0].fx.units.items[0].payload.sidechain;
    try testing.expect(duck.external_only);
    try testing.expectEqual(@as(f32, 0.6), duck.mix);
    try testing.expectEqual(@as(f32, -25), duck.threshold_db);
    try testing.expectEqual(@as(f32, 3), duck.attack_ms);
    try testing.expectEqual(@as(f32, 210), duck.release_ms);
    const sc = duck.sidechain_source.?;
    try testing.expectEqual(@as(u16, 7), sc.track);
    try testing.expectEqual(@as(?u8, 2), sc.pad);
}

test "save/load round-trip persists group sidechain source" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("sidechain_group.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const g = try session.addGroup("drums");
    const unit = try session.racks.items[0].fx.insert(testing.allocator, 0, .sidechain, session.project.sample_rate);
    unit.payload.sidechain.sidechain_source = .{ .track = g, .pad = null, .is_group = true };

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    const sc = loaded.racks.items[0].fx.units.items[0].payload.sidechain.sidechain_source.?;
    try testing.expectEqual(@as(u16, g), sc.track);
    try testing.expect(sc.is_group);
    try testing.expectEqual(@as(?u8, null), sc.pad);
}

test "save/load round-trip persists a track's aux sends (master + group)" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("sends.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const g = try session.addGroup("verb");
    session.setTrackSend(0, 0, .master, -6.0, true);
    session.setTrackSend(0, 1, .{ .group = g }, -12.0, false);
    for (2..project_mod.max_sends_per_track) |slot|
        session.setTrackSend(0, @intCast(slot), .master, -18.0, false);

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    const sends = loaded.project.tracks.items[0].sends;
    const send0 = sends[0].?;
    try testing.expectEqual(project_mod.SendTarget.master, send0.target);
    try testing.expectApproxEqAbs(types.dbToGain(-6.0), send0.level, 1e-4);
    try testing.expect(send0.pre_fader);
    const send1 = sends[1].?;
    try testing.expectEqual(g, send1.target.group);
    try testing.expectApproxEqAbs(types.dbToGain(-12.0), send1.level, 1e-4);
    try testing.expect(!send1.pre_fader);
    const last = sends[project_mod.max_sends_per_track - 1].?;
    try testing.expectEqual(project_mod.SendTarget.master, last.target);
    try testing.expectApproxEqAbs(types.dbToGain(-18.0), last.level, 1e-4);
}

test "save/load keeps exact send gains at the limits and between them" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const group = try session.addGroup("echo");
    const levels = [_]f32{ -60, -11.5, -12.25, -6.25, -10.25, 10.25, 11, 12 };
    for (levels, 0..) |db, i| {
        session.setTrackSend(0, @intCast(i), if (i % 2 == 0) .master else .{ .group = group }, db, i % 3 == 0);
    }

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    for (session.project.tracks.items[0].sends, loaded.project.tracks.items[0].sends, levels) |a, b, db| {
        errdefer std.debug.print("send level {d} dB\n", .{db});
        try testing.expectEqual(a, b);
    }
}

test "sidechain defaults to a track source without sends" {
    const testing = std.testing;
    const snap: Snapshot = .{
        .sample_rate = 48_000,
        .tracks = &.{.{ .name = "bass" }},
        .racks = &.{.{
            .label = "bass",
            .content = .empty,
            .fx_chain = &.{
                .{ .content = .{ .sidechain = .{ .sidechain_source = 3 } } },
            },
        }},
    };
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();
    const sc = session.racks.items[0].fx.units.items[0].payload.sidechain.sidechain_source.?;
    try testing.expectEqual(@as(u16, 3), sc.track);
    try testing.expect(!sc.is_group);
    for (session.project.tracks.items[0].sends) |s| try testing.expectEqual(@as(?project_mod.SendSlot, null), s);
}

test "saving during clip automation preserves the underlying synth patch" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    const synth = &session.racks.items[0].instrument.poly_synth;
    synth.macro1 = 0.52;
    synth.mod_matrix[0].depth = 0.22;
    try session.stampClipAtTick(0, 0);
    const clip = session.arrangement.lane(0).?.clipAt(0).?;
    for ([_]u16{ 99, PolySynth.matrixParamId(0, 2) }) |id| {
        const points = try clip.automation.synthParamPoints(session.allocator, 0, id);
        try automation_mod.setPoint(session.allocator, points, 0, 0);
    }
    session.setSongMode(true);
    var block: [512]types.Sample = undefined;
    session.engine.process(&block);
    try testing.expectEqual(0, synth.macro1);
    try testing.expectEqual(0, synth.mod_matrix[0].depth);

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    loaded.setSongMode(false);
    loaded.engine.process(&block);
    const restored = &loaded.racks.items[0].instrument.poly_synth;
    try testing.expectEqual(0.52, restored.macro1);
    try testing.expectEqual(0.22, restored.mod_matrix[0].depth);
    try testing.expectEqual(0.52, synth.toPatch().macro1);
}

test "save/load keeps sample automation whose ids overlap synth parameters" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    for ([_]rack_mod.InstrumentKind{ .sampler, .drum_machine, .slicer }, 0..) |kind, i| {
        if (i != 0) _ = try session.addTrack("samples");
        try session.setInstrument(i, kind);
        try session.stampClipAtTick(i, 0);
        const clip = session.arrangement.lane(i).?.clipAt(0).?;
        // Attack on a sampler, pad 1 or slice 1 shares id 3 with synth unison.
        const points = try clip.automation.synthParamPoints(session.allocator, 0, 3);
        try automation_mod.setPoint(session.allocator, points, 0, 0.02);
    }

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    for (loaded.arrangement.lanes.items) |*lane| {
        const attack = lane.clipAt(0).?.automation.findSynthParam(0, 3).?;
        try testing.expectEqual(@as(f32, 0.02), attack[0].value);
    }
}

test "save/load keeps removed FX targets from driving newly inserted units" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const sr = session.project.sample_rate;
    for (0..4) |i| {
        if (i != 0) _ = try session.addTrack("lead");
        try session.setInstrument(i, .poly_synth);
        const rack = session.racks.items[i];
        const id = (try rack.fx.insert(session.allocator, 0, .sat, sr)).instance_id;
        const target: @import("dsp/controller.zig").Target = .{
            .track = @intCast(i),
            .instance_id = id,
            .param_id = 2,
            .center = 0.5,
            .lo = 0,
            .hi = 1,
        };
        switch (i) {
            0 => {
                try session.stampClipAtTick(i, 0);
                const clip = session.arrangement.lane(i).?.clipAt(0).?;
                const points = try clip.automation.synthParamPoints(session.allocator, id, 2);
                try automation_mod.setPoint(session.allocator, points, 0, 0.3);
            },
            1 => rack.instrument.poly_synth.mod_matrix[0] = .{ .source = .mac1, .dest = 2, .depth = 0.5, .fx_instance_id = id },
            2 => {
                session.project.controllers[0] = .{};
                session.project.controllers[0].?.targets[0] = target;
            },
            3 => session.project.cc_bindings[0] = .{ .cc = 74, .target = target },
            else => unreachable,
        }
        rack.fx.remove(session.allocator, 0);
    }

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    for (loaded.racks.items, session.racks.items) |rack, original| {
        const unit = try rack.fx.insert(loaded.allocator, 0, .sat, sr);
        try testing.expectEqual(original.fx.next_instance_id, unit.instance_id);
    }
}

test "save/load round-trip persists an FX-unit-targeted automation lane (instance_id)" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("fx_automation.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const sat_unit = try session.racks.items[0].fx.insert(testing.allocator, 0, .sat, session.project.sample_rate);
    try session.arrangement.lane(0).?.place(
        session.allocator,
        try ws_arrangement.Clip.initMelodic(session.allocator, 0, 32, &.{}, 1.0),
    );
    const clip = session.arrangement.lane(0).?.clipAt(0).?;
    const points = try clip.automation.synthParamPoints(session.allocator, sat_unit.instance_id, 2); // sat mix
    try automation_mod.setPoint(session.allocator, points, 0.0, 0.4);
    try automation_mod.setPoint(session.allocator, points, 4.0, 0.9);
    try testing.expect(automation_mod.setCurve(points.*, 0.0, .hold));

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    // A fresh session's FX chain reallocates instance ids from 1, same order
    // as it was built, so the reloaded unit gets the same id back.
    const loaded_unit = loaded.racks.items[0].fx.units.items[0];
    try testing.expectEqual(sat_unit.instance_id, loaded_unit.instance_id);
    const loaded_clip = loaded.arrangement.lane(0).?.clipAt(0).?;
    const loaded_points = loaded_clip.automation.findSynthParam(loaded_unit.instance_id, 2).?;
    try testing.expectEqual(@as(usize, 2), loaded_points.len);
    try testing.expectApproxEqAbs(@as(f32, 0.4), loaded_points[0].value, 1e-6);
    // Through a real file, not just the snapshot structs: the segment shape
    // is what the encoding has to carry.
    try testing.expectEqual(automation_mod.Curve.hold, loaded_points[0].curve);
    try testing.expectEqual(automation_mod.Curve.linear, loaded_points[1].curve);
}

test "save/load round-trip persists the project temperament onto every synth" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("tuning.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    session.setTuning(tuning_mod.Preset.werckmeister3.tuning(2));

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    try testing.expectEqual(@as(u4, 2), loaded.project.tuning.root);
    try testing.expectApproxEqAbs(
        tuning_mod.Preset.werckmeister3.table()[1],
        loaded.project.tuning.cents[1],
        1e-4,
    );
    // The point of saving it: the reloaded instruments actually play in it.
    // Every chromatic instrument, not just the synths - a sampler left in
    // 12-TET would beat against them.
    for (loaded.racks.items) |rack| {
        switch (rack.instrument) {
            .poly_synth => |*s| try testing.expectEqual(loaded.project.tuning, s.tuning),
            .sampler => |*s| try testing.expectEqual(loaded.project.tuning, s.tuning),
            .soundfont, .acoustic => |*s| try testing.expectEqual(loaded.project.tuning, s.tuning),
            else => {},
        }
    }
}

test "a track added after the temperament was chosen joins it" {
    const testing = std.testing;
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    session.setTuning(tuning_mod.Preset.pythagorean.tuning(0));

    const idx = try session.insertTrack(@intCast(session.racks.items.len), "late");
    try session.setInstrument(idx, .sampler);
    try testing.expectEqual(
        session.project.tuning,
        session.racks.items[idx].instrument.sampler.tuning,
    );
}

test "load clamps a hand-edited tuning offset instead of rendering silence" {
    const testing = std.testing;
    var snap = persist_types.Snapshot{
        .tracks = &.{.{ .name = "lead" }},
        .racks = &.{.{ .label = "lead", .content = .{ .poly_synth = .{} } }},
    };
    snap.tuning.cents[3] = std.math.nan(f32);
    snap.tuning.cents[4] = 1e9;

    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();
    try testing.expectApproxEqAbs(@as(f32, 0), session.project.tuning.cents[3], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1200.0), session.project.tuning.cents[4], 1e-6);
}

test "project save leaves an existing .tmp sibling intact" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();

    try path.tmp.dir.writeFile(testing.io, .{ .sub_path = "proj.wsj.tmp", .data = "another writer" });
    try save(testing.allocator, &session, testing.io, try path.get());
    const original = try path.tmp.dir.readFileAlloc(testing.io, "proj.wsj.tmp", testing.allocator, .limited(32));
    defer testing.allocator.free(original);
    try testing.expectEqualStrings("another writer", original);
}

test "failed save removes temporary project file" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("blocked.wsj");
    try std.Io.Dir.cwd().createDirPath(testing.io, wsj_path);

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try testing.expectError(error.IsDir, save(testing.allocator, &session, testing.io, wsj_path));

    var tmp_path_buf: [68]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, "{s}.tmp", .{wsj_path});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, tmp_path, .{}));
}

// `wstudio.o.default_drum_steps`/`default_slicer_steps`/
// `default_pattern_length_beats` shape a *new* instrument only. A file
// carries its own, so loading one must not inherit whatever the user's
// config happens to say - the load session's defaults are set deliberately
// wrong here to catch that.
test "a loaded project keeps its own pattern shape, not the config defaults" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("shape.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .drum_machine);
    session.racks.items[0].instrument.drum_machine.setStepCount(48);
    _ = try session.addTrack("keys");
    try session.setInstrument(1, .poly_synth);
    session.racks.items[1].pattern_player.?.length_beats = 12.0;
    _ = try session.addTrack("chops");
    try session.setInstrument(2, .slicer);
    session.racks.items[2].instrument.slicer.setStepCount(24);

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    loaded.defaults = .{ .drum_steps = 8, .slicer_steps = 8, .pattern_length_beats = 1.0, .swing = 70.0 };

    try testing.expectEqual(@as(u16, 48), loaded.racks.items[0].instrument.drum_machine.step_count);
    try testing.expectEqual(@as(f64, 12.0), loaded.racks.items[1].pattern_player.?.length_beats);
    try testing.expectEqual(@as(u8, 24), loaded.racks.items[2].instrument.slicer.step_count);
}

test "save/load keeps a slicer name before audio is loaded" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .slicer);
    session.racks.items[0].instrument.slicer.rename("Break");

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    try testing.expectEqualStrings("Break", loaded.racks.items[0].instrument.slicer.clipName());
}

test "save/load round-trip persists a slicer's slices, pattern, and swing" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("slicer.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .slicer);
    {
        const sl = &session.racks.items[0].instrument.slicer;
        sl.sliceInto(4);
        sl.slices[2].gain = 1.5;
        sl.slices[2].pan = -0.3;
        sl.slices[2].reverse = true;
        sl.toggleStep(2, 5);
        sl.setStepVel(2, 5, 90);
        sl.setStepCount(24);
        sl.setSwing(65.0);
    }

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const sl = &loaded.racks.items[0].instrument.slicer;
    try testing.expectEqual(@as(u8, 4), sl.slice_count);
    try testing.expectApproxEqAbs(@as(f32, 1.5), sl.slices[2].gain, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -0.3), sl.slices[2].pan, 1e-4);
    try testing.expect(sl.slices[2].reverse);
    try testing.expectApproxEqAbs(@as(f32, 0.25), sl.slices[1].start_norm, 1e-4);
    try testing.expect(sl.stepActive(2, 5));
    try testing.expectEqual(@as(u8, 90), sl.stepVel(2, 5));
    try testing.expectEqual(@as(u8, 24), sl.step_count);
    try testing.expectApproxEqAbs(@as(f32, 65.0), sl.swing.load(.monotonic), 1e-4);
}

test "save/load round-trip persists pad modes across sampler, drum, and slicer" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("mod.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .sampler);
    _ = try session.addTrack("drum");
    try session.setInstrument(1, .drum_machine);
    _ = try session.addTrack("slice");
    try session.setInstrument(2, .slicer);

    {
        const s = &session.racks.items[0].instrument.sampler;
        s.pad.mod_rate_hz = 5.5;
        s.pad.mod_depth = 0.7;
        s.pad.mod_shape = .square;
        s.pad.mod_dest = .filter;
        s.pad.loop = .ping_pong;
        s.pad.warp_method = .tones;
    }
    {
        const dm = &session.racks.items[1].instrument.drum_machine;
        try dm.loadKitVariant(drum_kit.byName("digital").?);
        dm.pads[0].?.pad.mod_rate_hz = 3.25;
        dm.pads[0].?.pad.mod_depth = 0.4;
        dm.pads[0].?.pad.mod_shape = .triangle;
        dm.pads[0].?.pad.mod_dest = .pan;
        dm.pads[0].?.pad.loop = .forward;
        dm.pads[0].?.pad.warp_method = .tones;
    }
    {
        const sl = &session.racks.items[2].instrument.slicer;
        sl.sliceInto(2);
        sl.slices[1].mod_rate_hz = 8.0;
        sl.slices[1].mod_depth = 1.0;
        sl.slices[1].mod_shape = .saw;
        sl.slices[1].mod_dest = .pitch;
        sl.slices[1].loop = .forward;
        sl.slices[1].warp_method = .tones;
    }

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const s = &loaded.racks.items[0].instrument.sampler;
    try testing.expectApproxEqAbs(@as(f32, 5.5), s.pad.mod_rate_hz, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.7), s.pad.mod_depth, 1e-4);
    try testing.expectEqual(lfo_mod.Shape.square, s.pad.mod_shape);
    try testing.expectEqual(pad_mod.ModDest.filter, s.pad.mod_dest);
    try testing.expectEqual(pad_mod.LoopMode.ping_pong, s.pad.loop);
    try testing.expectEqual(pad_mod.WarpMethod.tones, s.pad.warp_method);

    const dm = &loaded.racks.items[1].instrument.drum_machine;
    try testing.expectApproxEqAbs(@as(f32, 3.25), dm.pads[0].?.pad.mod_rate_hz, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.4), dm.pads[0].?.pad.mod_depth, 1e-4);
    try testing.expectEqual(lfo_mod.Shape.triangle, dm.pads[0].?.pad.mod_shape);
    try testing.expectEqual(pad_mod.ModDest.pan, dm.pads[0].?.pad.mod_dest);
    try testing.expectEqual(pad_mod.LoopMode.forward, dm.pads[0].?.pad.loop);
    try testing.expectEqual(pad_mod.WarpMethod.tones, dm.pads[0].?.pad.warp_method);

    const sl = &loaded.racks.items[2].instrument.slicer;
    try testing.expectApproxEqAbs(@as(f32, 8.0), sl.slices[1].mod_rate_hz, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1.0), sl.slices[1].mod_depth, 1e-4);
    try testing.expectEqual(lfo_mod.Shape.saw, sl.slices[1].mod_shape);
    try testing.expectEqual(pad_mod.ModDest.pitch, sl.slices[1].mod_dest);
    try testing.expectEqual(pad_mod.LoopMode.forward, sl.slices[1].loop);
    try testing.expectEqual(pad_mod.WarpMethod.tones, sl.slices[1].warp_method);
}

test "save/load keeps row loops with a shorter variant active" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .drum_machine);
    _ = try session.addTrack("chops");
    try session.setInstrument(1, .slicer);
    session.racks.items[1].instrument.slicer.sliceInto(2);
    inline for (.{ &session.racks.items[0].instrument.drum_machine, &session.racks.items[1].instrument.slicer }) |grid| {
        grid.setStepCount(128);
        grid.setLaneLen(0, 95);
        try testing.expect(grid.addVariant());
        grid.setStepCount(64);
    }

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    inline for (.{ &loaded.racks.items[0].instrument.drum_machine, &loaded.racks.items[1].instrument.slicer }) |grid| {
        try testing.expectEqual(64, grid.step_count);
        grid.selectVariant(0);
        try testing.expectEqual(128, grid.step_count);
        try testing.expectEqual(95, grid.laneLen(0));
    }
}

test "save/load round-trip persists a slicer's variant bank and choke groups" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("slvar.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .slicer);
    {
        const sl = &session.racks.items[0].instrument.slicer;
        sl.sliceInto(4);
        sl.toggleStep(0, 0); // variant A: slice 0 on step 0
        try testing.expect(sl.addVariant()); // B active, copy of A
        sl.toggleStep(0, 0); // B diverges: off
        sl.toggleStep(3, 7);
        sl.setStepVel(3, 7, 60);
        sl.choke_group[0] = 1;
        sl.choke_group[1] = 1;
        sl.choke_group[2] = 0; // proves the array round-trips per-slice, not just uniformly
        sl.setSliceLen(2, 7); // a row that wraps early has to survive the file
    }

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const sl = &loaded.racks.items[0].instrument.slicer;
    try testing.expectEqual(@as(u8, 2), sl.variant_count);
    try testing.expectEqual(@as(u8, 1), sl.variant); // B was active at save
    try testing.expect(!sl.stepActive(0, 0));
    try testing.expect(sl.stepActive(3, 7));
    try testing.expectEqual(@as(u8, 60), sl.stepVel(3, 7));
    sl.selectVariant(0);
    try testing.expect(sl.stepActive(0, 0)); // A intact through the file
    try testing.expect(!sl.stepActive(3, 7));
    try testing.expectEqual(@as(u8, 1), sl.choke_group[0]);
    try testing.expectEqual(@as(u8, 1), sl.choke_group[1]);
    try testing.expectEqual(@as(u8, 0), sl.choke_group[2]);
    try testing.expectEqual(@as(u16, 7), sl.sliceSteps(2, sl.step_count));
    try testing.expectEqual(sl.step_count, sl.sliceSteps(3, sl.step_count));
}

test "save/load round-trip keeps a slicer lane's stamped clips playable in song mode" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("slsong.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .slicer);
    {
        const sl = &session.racks.items[0].instrument.slicer;
        sl.sliceInto(4);
        sl.toggleStep(2, 0);
    }
    try session.stampClip(0, 0);

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const lane = loaded.arrangement.lane(0).?;
    try testing.expectEqual(@as(usize, 1), lane.clips.items.len);
    try testing.expect(lane.clips.items[0].content == .drum);

    loaded.setSongMode(true);
    const sl = &loaded.racks.items[0].instrument.slicer;
    try testing.expect(sl.song_mode);
    try testing.expect(sl.song_clip_count == 1);
    try testing.expect(sl.song_clips[0].midi[2][0] != null);
}

test "save/load keeps short chops at both ends of a sample" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .slicer);
    const sl = &session.racks.items[0].instrument.slicer;
    const samples = try testing.allocator.alloc(f32, 96_000);
    @memset(samples, 0);
    sl.setSamples(samples, "loop");
    sl.sliceInto(2);
    sl.setParamAbsolute(Slicer.paramId(0, 1), 0.005);
    sl.setParamAbsolute(Slicer.paramId(1, 0), 0.995);

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    const restored = &loaded.racks.items[0].instrument.slicer;
    try testing.expectEqual(sl.slices[0].end_norm, restored.slices[0].end_norm);
    try testing.expectEqual(sl.slices[1].start_norm, restored.slices[1].start_norm);
}

test "save/load keeps a slice release shorter than a millisecond" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefaultWithSampleRate(testing.allocator, 48_000);
    defer session.deinit();
    try session.setInstrument(0, .slicer);
    const sl = &session.racks.items[0].instrument.slicer;
    const samples = try testing.allocator.alloc(f32, 48);
    @memset(samples, 0);
    sl.setSamples(samples, "click");
    sl.sliceInto(2);
    sl.setParamAbsolute(Slicer.paramId(0, 6), 0.005);
    try testing.expectEqual(@as(f32, 0.0005), sl.slices[0].release_s);

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    try testing.expectEqual(sl.slices[0].release_s, loaded.racks.items[0].instrument.slicer.slices[0].release_s);
}

test "save/load keeps a split slice's inherited attack" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .slicer);
    const sl = &session.racks.items[0].instrument.slicer;
    const samples = try testing.allocator.alloc(f32, session.project.sample_rate);
    @memset(samples, 0);
    sl.setSamples(samples, "loop");
    sl.setParamAbsolute(Slicer.paramId(0, 3), 0.8);
    try testing.expect(sl.splitSlice(0));
    try testing.expectEqual(@as(f32, 0.8), sl.slices[1].attack_s);

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    const restored = &loaded.racks.items[0].instrument.slicer;
    try testing.expectEqual(sl.slices[1].attack_s, restored.slices[1].attack_s);
}

test "save/load round-trip restores a slicer's user-loaded sample audio" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("slicer2.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .slicer);
    const distinct_samples = [_]f32{ 0.25, 0.5, 0.75, 1.0, 0.5, 0.25 };
    {
        const sl = &session.racks.items[0].instrument.slicer;
        testing.allocator.free(sl.samples);
        const owned = try testing.allocator.dupe(f32, &distinct_samples);
        sl.samples = owned;
        for (&sl.slices) |*p| p.samples = owned;
        sl.user_sample = true;
        sl.sliceInto(2);
    }

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const sl = &loaded.racks.items[0].instrument.slicer;
    try testing.expectEqual(distinct_samples.len, sl.samples.len);
    for (distinct_samples, sl.samples) |a, b| try testing.expectApproxEqAbs(a, b, 1e-3);
    try testing.expectEqual(@as(u8, 2), sl.slice_count); // saved slicing survives the audio reload
}

// Every parameter an effect or a pad exposes, moved off its default. A field
// missing from a snapshot type saves and re-saves cleanly at the default, so
// only a changed value shows the loss.
test "save/load round-trip keeps every effect and pad parameter" {
    const testing = std.testing;
    const fx_params = @import("dsp/fx_params.zig");
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    for (std.enums.values(rack_mod.FxKind)) |kind| {
        if (kind == .clap or kind == .vst3) continue;
        const unit = try session.master_fx.insert(testing.allocator, session.master_fx.units.items.len, kind, session.project.sample_rate);
        for (0..fx_params.paramCount(kind)) |idx| {
            if (!fx_params.isAutomatable(kind, idx)) continue;
            const range = fx_params.paramRange(&unit.payload, idx);
            const at_default = fx_params.getParam(&unit.payload, idx);
            // Whichever third of the range the default is not in. Whole-number
            // params round it, and a two-way switch still flips.
            const low = range[0] + (range[1] - range[0]) * 0.3;
            const high = range[0] + (range[1] - range[0]) * 0.7;
            fx_params.setParamAbsolute(&unit.payload, idx, if (at_default > (low + high) / 2) low else high);
        }
    }
    session.syncMasterChain();

    try session.setInstrument(0, .sampler);
    const samples = try testing.allocator.alloc(f32, 48_000);
    @memset(samples, 0.25);
    session.racks.items[0].instrument.sampler.setSamples(samples, "pad");
    const pad = &session.racks.items[0].instrument.sampler.pad;
    for (0..pad_mod.param_count) |id| {
        const before = pad_mod.paramValue(pad, @intCast(id)).?;
        pad_mod.setParamAbsolute(pad, @intCast(id), if (before > 0.5) before * 0.75 else before + 0.1);
        if (pad_mod.paramValue(pad, @intCast(id)).? == before) pad_mod.setParamAbsolute(pad, @intCast(id), 1);
    }

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    for (session.master_fx.units.items, loaded.master_fx.units.items) |*saved, *read| {
        const kind = saved.*.kind();
        for (0..fx_params.paramCount(kind)) |idx| {
            errdefer std.debug.print("{t} param {d} ({s}) did not survive\n", .{ kind, idx, fx_params.paramName(&saved.*.payload, idx) });
            try testing.expectApproxEqAbs(fx_params.getParam(&saved.*.payload, idx), fx_params.getParam(&read.*.payload, idx), 1e-3);
        }
    }
    const read_pad = &loaded.racks.items[0].instrument.sampler.pad;
    for (0..pad_mod.param_count) |id| {
        errdefer std.debug.print("pad param {d} did not survive\n", .{id});
        try testing.expectApproxEqAbs(pad_mod.paramValue(pad, @intCast(id)).?, pad_mod.paramValue(read_pad, @intCast(id)).?, 1e-3);
    }
}

const param_positions = [_]f32{ 0, 0.371, 1 };

fn paramAt(range: [2]f32, pos: f32) f32 {
    return if (pos == 1) range[1] else range[0] + (range[1] - range[0]) * pos;
}

fn testCurve(points: *[]AutomationPoint, range: [2]f32) !void {
    const aa = std.testing.allocator;
    points.* = try aa.dupe(AutomationPoint, &.{
        .{ .beat = 0, .value = range[0], .curve = .hold },
        .{ .beat = 0.731, .value = paramAt(range, param_positions[1]), .curve = .ease },
        .{ .beat = 4, .value = range[1], .curve = .linear },
    });
}

test "parameter sweep: built-in effects and their automation survive reload and JSON" {
    const testing = std.testing;
    const fx_params = @import("dsp/fx_params.zig");
    var path = TestProjectPath.init();
    defer path.deinit();
    for (param_positions) |pos| {
        var session = try Session.initDefault(testing.allocator);
        defer session.deinit();
        try session.setInstrument(0, .poly_synth);
        try session.stampClip(0, 0);
        const clip = &session.arrangement.lane(0).?.clips.items[0];
        const fx = &session.racks.items[0].fx;
        for (std.enums.values(rack_mod.FxKind)) |kind| {
            if (kind == .clap or kind == .vst3) continue;
            const unit = try fx.insert(testing.allocator, fx.units.items.len, kind, session.project.sample_rate);
            unit.setBypassed(pos == 1);
            for (0..fx_params.paramCount(kind)) |idx| {
                if (!fx_params.isAutomatable(kind, idx)) continue;
                const range = fx_params.paramRange(&unit.payload, idx);
                fx_params.setParamAbsolute(&unit.payload, idx, paramAt(range, pos));
                try testCurve(try clip.automation.synthParamPoints(testing.allocator, unit.instance_id, @intCast(idx)), range);
            }
        }
        const file = try path.get();
        var loaded = try testRoundTrip(&session, file);
        defer loaded.deinit();
        for (fx.units.items, loaded.racks.items[0].fx.units.items) |a, b| {
            const kind = a.kind();
            try testing.expectEqual(kind, b.kind());
            try testing.expectEqual(a.bypassed, b.bypassed);
            try testing.expectEqual(a.instance_id, b.instance_id);
            for (0..fx_params.paramCount(kind)) |idx| {
                errdefer std.debug.print("{t} {s} at {d}\n", .{ kind, fx_params.paramName(&a.payload, idx), pos });
                try testing.expectEqual(fx_params.getParam(&a.payload, idx), fx_params.getParam(&b.payload, idx));
            }
        }
        const after = &loaded.arrangement.lane(0).?.clips.items[0];
        try testing.expectEqualDeep(clip.automation.synth_params.items, after.automation.synth_params.items);
        try expectDemoConversion(file);
        try expectDemoResave(file);
    }
}

// Ask the editor setters for the limits, including discrete rows that
// have no entry in the automation picker.
fn setTestParam(device: anytype, id: u16, pos: f32) void {
    device.setParamAbsolute(id, -100_000);
    const lo = device.paramValue(id).?;
    device.setParamAbsolute(id, 100_000);
    const hi = device.paramValue(id).?;
    device.setParamAbsolute(id, paramAt(.{ lo, hi }, pos));
}

test "parameter sweep: instrument controls, notes and clip automation survive reload and JSON" {
    const testing = std.testing;
    const aa = testing.allocator;
    var path = TestProjectPath.init();
    defer path.deinit();
    for (param_positions, 0..) |pos, pass| {
        var session = try Session.initDefault(aa);
        defer session.deinit();
        const kinds = [_]rack_mod.InstrumentKind{ .poly_synth, .sampler, .drum_machine, .slicer, .soundfont, .acoustic };
        for (kinds, 0..) |kind, i| {
            if (i != 0) _ = try session.addTrack(@tagName(kind));
            try session.setInstrument(i, kind);
        }
        const racks = session.racks.items;
        const synth = &racks[0].instrument.poly_synth;
        const table = ([_]synth_mod.BundledWavetable{ .basic, .formant, .analog })[pass];
        try synth.selectBundledWavetables(table, table, table);
        for (&synth.macro_labels) |*label| label.set("Grain / écho");
        var param_ids: std.ArrayList(u16) = .empty;
        defer param_ids.deinit(aa);
        for (0..1 << 16) |n| {
            const id: u16 = @intCast(n);
            if (synth.paramValue(id) == null) continue;
            // Only active points are project data. Compare those via SynthSnap.
            if (id >= synth_mod.lfo_custom_id_base and id < synth_mod.lfo_custom_id_base + 3 * synth_mod.lfo_custom_ids_per_slot) continue;
            if (id >= synth_mod.lfo_curve_id_base and id < synth_mod.lfo_wave_id_base) continue;
            try param_ids.append(aa, id);
            if (PolySynth.matrixParamAddr(id)) |addr| {
                if (addr.field == 1) {
                    const ids = PolySynth.mod_dest_ids;
                    synth.setParamAbsolute(id, @floatFromInt(ids[@intFromFloat(pos * (ids.len - 1))]));
                    continue;
                }
            }
            setTestParam(synth, id, pos);
        }
        for (&synth.lfo_custom, &synth.lfo_custom_count) |*points, *count| {
            count.* = @intFromFloat(@round(pos * synth_mod.max_lfo_shape_points));
            for (points[0..count.*]) |*pt| pt.* = .{ .phase = pos, .value = pos * 2 - 1, .curve = 1 - pos * 2 };
        }
        const sampler = &racks[1].instrument.sampler;
        const dm = &racks[2].instrument.drum_machine;
        const sl = &racks[3].instrument.slicer;
        try dm.loadKitVariant(drum_kit.byName("digital").?);
        const samples = try aa.alloc(f32, 48_000);
        @memset(samples, 0.125);
        sampler.setSamples(samples, "sample");
        sampler.pad.user_sample = true;
        sl.setSamples(try aa.dupe(f32, samples), "break");
        for (0..pad_mod.param_count) |n| {
            const id: u16 = @intCast(n);
            inline for (.{ sampler, dm, sl }) |device| setTestParam(device, id, pos);
        }
        setTestParam(sampler, Sampler.root_note_id, pos);
        setTestParam(sampler, Sampler.mono_id, pos);
        const sf2 = try soundfont_mod.buildTestSf2(aa, true, session.project.sample_rate);
        defer aa.free(sf2);
        try racks[4].instrument.soundfont.loadSf2(sf2);
        try racks[5].instrument.acoustic.loadBuiltin(testing.io, .harpsichord);
        for (0..4) |id| {
            setTestParam(&racks[4].instrument.soundfont, @intCast(id), pos);
            setTestParam(&racks[5].instrument.acoustic, @intCast(id), pos);
        }

        for (racks, 0..) |rack, i| {
            const swing = 50 + pos * 25;
            if (rack.pattern_player) |*pp| {
                pp.setSwing(swing);
                pp.addNote(.{
                    .pitch = @intFromFloat(pos * 127),
                    .start_beat = pos * 3,
                    .duration_beat = 0.03125 + pos * 3,
                    .velocity = pos,
                    .channel = @intFromFloat(pos * 15),
                    .midi_track = @intFromFloat(pos * 65535),
                    .art = .{ .pan = pos * 2 - 1, .fine_cents = pos * 200 - 100, .release_scale = 0.1 + pos * 3.9 },
                });
            } else switch (rack.instrument) {
                inline .drum_machine, .slicer => |*grid| {
                    grid.setSwing(swing);
                    grid.toggleStep(0, 0);
                    grid.setStepVel(0, 0, @intFromFloat(pos * 127));
                    grid.setStepTune(0, 0, @intFromFloat(pos * 48 - 24));
                    grid.setStepProb(0, 0, @intFromFloat(pos * 100));
                    grid.setStepMicro(0, 0, @intFromFloat(pos * 100 - 50));
                    grid.setStepRetrig(0, 0, @intFromFloat(pos * 8));
                    grid.setStepCond(0, 0, synth_mod.enumFromValue(DrumMachine.Cond, pos * (@typeInfo(DrumMachine.Cond).@"enum".fields.len - 1)));
                },
                else => unreachable,
            }
            try session.stampClip(i, 0);
            const clip = &session.arrangement.lane(i).?.clips.items[0];
            const params = switch (rack.instrument) {
                .drum_machine => DrumMachine.automatableParams(0),
                .slicer => Slicer.automatableParams(0),
                else => rack.instrument.automatableParams(),
            };
            for (params) |param| {
                try testCurve(try clip.automation.synthParamPoints(aa, 0, param.id), param.range);
            }
        }
        const file = try path.get();
        var loaded = try testRoundTrip(&session, file);
        defer loaded.deinit();
        const after = loaded.racks.items;
        const restored = &after[0].instrument.poly_synth;
        for (param_ids.items) |id| {
            errdefer std.debug.print("synth {d} at {d}\n", .{ id, pos });
            try testing.expectEqual(synth.paramValue(id), restored.paramValue(id));
        }
        try testing.expectEqualDeep(synthToSnap(synth), synthToSnap(restored));
        for (0..pad_mod.param_count) |n| {
            const id: u16 = @intCast(n);
            errdefer std.debug.print("pad {d} at {d}\n", .{ id, pos });
            try testing.expectEqual(sampler.paramValue(id), after[1].instrument.sampler.paramValue(id));
            try testing.expectEqual(dm.paramValue(id), after[2].instrument.drum_machine.paramValue(id));
            try testing.expectEqual(sl.paramValue(id), after[3].instrument.slicer.paramValue(id));
        }
        try testing.expectEqual(sampler.root_note, after[1].instrument.sampler.root_note);
        try testing.expectEqual(sampler.mono, after[1].instrument.sampler.mono);
        for (0..4) |i| {
            const id: u16 = @intCast(i);
            try testing.expectEqual(racks[4].instrument.soundfont.paramValue(id), after[4].instrument.soundfont.paramValue(id));
            try testing.expectEqual(racks[5].instrument.acoustic.paramValue(id), after[5].instrument.acoustic.paramValue(id));
        }
        for (racks, 0..) |_, i| {
            if (racks[i].pattern_player) |*pp| {
                const restored_pp = &after[i].pattern_player.?;
                try testing.expectEqual(pp.swing.load(.monotonic), restored_pp.swing.load(.monotonic));
                try testing.expectEqualDeep(pp.notes[0..pp.note_count], restored_pp.notes[0..restored_pp.note_count]);
            }
            const a = session.arrangement.lane(i).?.clips.items[0];
            const b = loaded.arrangement.lane(i).?.clips.items[0];
            try testing.expectEqualDeep(a.content, b.content);
            try testing.expectEqualDeep(a.automation.synth_params.items, b.automation.synth_params.items);
        }
        try expectDemoConversion(file);
        try expectDemoResave(file);
    }
}

test "parameter sweep: mixer, audio clips, takes and automation survive reload and JSON" {
    const testing = std.testing;
    const aa = testing.allocator;
    var path = TestProjectPath.init();
    defer path.deinit();
    for (param_positions, 0..) |pos, pass| {
        var session = try Session.initDefault(aa);
        defer session.deinit();
        const project = &session.project;
        project.tempo_bpm = paramAt(.{ 20, 400 }, pos);
        project.beats_per_bar = @intFromFloat(1 + 31 * pos);
        project.meter_denominator = ([_]u8{ 1, 8, 32 })[pass];
        try project.setSection(27, "Coda / ③");
        try project.setTempoPoint(.{ .beat = 5.125, .bpm = project.tempo_bpm, .ramp_to_next = pos > 0 });
        try project.setMeterPoint(.{ .beat = 8.375, .numerator = project.beats_per_bar, .denominator = project.meter_denominator });
        try session.setInstrument(0, .audio);
        const g = try session.addGroup("Bus");
        const group = &session.groups[g].?;
        const gain = paramAt(.{ -60, 12 }, pos);
        session.setGroupGain(g, gain);
        group.folded = pos != 0;
        group.muted = pos == 1;
        group.soloed = pos == 0;
        session.assignTrackGroup(0, g);
        const track = &project.tracks.items[0];
        track.gain_db = gain;
        track.pan = pos * 2 - 1;
        track.muted = pos == 0;
        track.soloed = pos == 1;
        track.color = @intFromFloat(pos * track_color_count);
        for (0..project_mod.max_sends_per_track) |i| {
            session.setTrackSend(0, @intCast(i), if (i % 2 == 0) .master else .{ .group = g }, gain, pos != 0);
        }
        const source = try project.addAudioSource("lead", 48_000, 2, &.{ 0.125, -0.5, 0.25, 0.125, -0.375, 0.25 });
        const alt = try project.addAudioSource("take", 44_100, 1, &.{ 0.125, -0.125 });
        var clip = ws_arrangement.Clip.initAudio(13, 159, .{
            .source_id = source,
            .source_start_frame = @intFromFloat(@round(pos * 2)),
            .source_length_frames = @intFromFloat(3 - @round(pos * 2)),
            .gain_db = paramAt(.{ -60, 24 }, pos),
            .fade_in_frames = @intFromFloat(pos * 207),
            .fade_out_frames = @intFromFloat(pos * 349),
            .fade_curve = if (pos == 0) .linear else .equal_power,
            .stretch_ratio = paramAt(.{ 0.125, 8 }, pos),
            .reverse = pos > 0,
        });
        clip.layer = @intFromFloat(pos * 255);
        try testing.expect(clip.addAudioTake(.{ .source_id = alt, .source_start_frame = 0, .source_length_frames = 2, .length_ticks = 19 }));
        const lane = session.arrangement.lane(0).?;
        try lane.place(aa, clip);
        const live = &lane.clips.items[0];
        try testCurve(&live.automation.gain, .{ -60, 12 });
        try testCurve(&live.automation.pan, .{ -1, 1 });
        for ([_]automation_mod.MixTarget{ .master_gain, .{ .group_gain = g }, .{ .send_level = .{ .track = 0, .slot = 7 } } }) |target| {
            for (live.automation.gain) |point| try session.setMixAutomationPoint(target, point);
        }
        session.setSongMode(pos > 0);

        const file = try path.get();
        var loaded = try testRoundTrip(&session, file);
        defer loaded.deinit();
        try testing.expectEqualDeep(track.*, loaded.project.tracks.items[0]);
        try testing.expectEqualDeep(live.content, loaded.arrangement.lane(0).?.clips.items[0].content);
        try testing.expectEqualDeep(session.mix_automation.items, loaded.mix_automation.items);
        try testing.expectEqual(group.gain_db, loaded.groups[g].?.gain_db);
        try testing.expectEqual(group.muted, loaded.groups[g].?.muted);
        try testing.expectEqual(group.soloed, loaded.groups[g].?.soloed);
        try testing.expectEqual(group.folded, loaded.groups[g].?.folded);
        try expectDemoConversion(file);
        try expectDemoResave(file);
    }
}

test "save/load round-trip persists master FX" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const sr = session.project.sample_rate;
    const alloc = testing.allocator;
    // Deliberately un-rack-like order: sat ahead of the gate, comp last.
    (try session.master_fx.insert(alloc, 0, .sat, sr)).payload.sat.drive_db = 18.0;
    (try session.master_fx.insert(alloc, 1, .gate, sr)).payload.gate.threshold_db = -42.0;
    const crush = try session.master_fx.insert(alloc, 2, .crush, sr);
    crush.payload.crush = .{ .bits = 6.0, .downsample = 8.0 };
    crush.setBypassed(true);
    (try session.master_fx.insert(alloc, 3, .chorus, sr)).payload.chorus.rate_hz = 1.5;
    (try session.master_fx.insert(alloc, 4, .phaser, sr)).payload.phaser.feedback = 0.7;
    (try session.master_fx.insert(alloc, 5, .comp, sr)).payload.comp.threshold_db = -9.0;
    (try session.master_fx.insert(alloc, 6, .utility, sr)).payload.utility.delay_frames = 127;
    {
        const utility = &session.master_fx.units.items[6].payload.utility;
        utility.noise_on = 1;
        utility.noise_color = 3;
        utility.noise_db = -30;
        utility.autogain_on = 1;
        utility.autogain_target_lufs = -16;
    }
    (try session.master_fx.insert(alloc, 7, .crossover, sr)).payload.crossover.low_gain_db = -9;
    (try session.master_fx.insert(alloc, 8, .reverb, sr)).payload.reverb.impulse = 1;
    session.syncMasterChain();

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const units = loaded.master_fx.units.items;
    try testing.expectEqual(@as(usize, 9), units.len);
    try testing.expectApproxEqAbs(@as(f32, 18.0), units[0].payload.sat.drive_db, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -42.0), units[1].payload.gate.threshold_db, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 6.0), units[2].payload.crush.bits, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 8.0), units[2].payload.crush.downsample, 1e-4);
    try testing.expect(units[2].bypassed);
    try testing.expectApproxEqAbs(@as(f32, 1.5), units[3].payload.chorus.rate_hz, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.7), units[4].payload.phaser.feedback, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -9.0), units[5].payload.comp.threshold_db, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 127), units[6].payload.utility.delay_frames, 1e-4);
    try testing.expectEqual(@as(f32, 1), units[6].payload.utility.noise_on);
    try testing.expectEqual(@as(f32, 3), units[6].payload.utility.noise_color);
    try testing.expectEqual(@as(f32, -30), units[6].payload.utility.noise_db);
    try testing.expectEqual(@as(f32, 1), units[6].payload.utility.autogain_on);
    try testing.expectEqual(@as(f32, -16), units[6].payload.utility.autogain_target_lufs);
    try testing.expectEqual(@as(f32, -9), units[7].payload.crossover.low_gain_db);
    try testing.expectEqual(@as(f32, 1), units[8].payload.reverb.impulse);
    // The bypassed crusher is still in the live chain; it fades itself out
    // rather than leaving the device list.
    try testing.expectEqual(@as(usize, 9), loaded.engine.master_chain.slice().len);
}

test "save/load round-trip persists a multiband compressor's crossover, style, and per-band params" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const sr = session.project.sample_rate;
    const alloc = testing.allocator;

    const mb = try session.master_fx.insert(alloc, 0, .mb_comp, sr);
    // Both above the struct's just-inserted 200/2000 defaults, so a
    // load-order bug that clamps `lo` against a still-default `hi` (see
    // `setXovers`'s doc comment) would corrupt this round-trip.
    mb.payload.mb_comp.setXoverHi(8000.0);
    mb.payload.mb_comp.setXoverLo(2500.0);
    mb.payload.mb_comp.attack_ms = 3.0;
    mb.payload.mb_comp.release_ms = 120.0;
    mb.payload.mb_comp.style = .ott;
    mb.payload.mb_comp.mix = 0.75;
    mb.payload.mb_comp.bands[0] = .{ .threshold_db = -22.0, .ratio = 5.0, .makeup_db = 1.0 };
    mb.payload.mb_comp.bands[1] = .{ .threshold_db = -19.0, .ratio = 6.0, .makeup_db = 2.0 };
    mb.payload.mb_comp.bands[2] = .{ .threshold_db = -15.0, .ratio = 2.5, .makeup_db = 0.5 };
    session.syncMasterChain();

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const units = loaded.master_fx.units.items;
    try testing.expectEqual(@as(usize, 1), units.len);
    const m = units[0].payload.mb_comp;
    try testing.expectApproxEqAbs(@as(f32, 2500.0), m.xover_lo_hz, 1e-2);
    try testing.expectApproxEqAbs(@as(f32, 8000.0), m.xover_hi_hz, 1e-2);
    try testing.expectApproxEqAbs(@as(f32, 3.0), m.attack_ms, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 120.0), m.release_ms, 1e-4);
    try testing.expectEqual(multiband_comp_mod.Style.ott, m.style);
    try testing.expectApproxEqAbs(@as(f32, 0.75), m.mix, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -22.0), m.bands[0].threshold_db, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 5.0), m.bands[0].ratio, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1.0), m.bands[0].makeup_db, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -19.0), m.bands[1].threshold_db, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 6.0), m.bands[1].ratio, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -15.0), m.bands[2].threshold_db, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 2.5), m.bands[2].ratio, 1e-4);
    try testing.expectEqual(@as(usize, 1), loaded.engine.master_chain.slice().len);
}

test "save/load round-trip persists an OTT unit's depth/time/gains and rederives its attack/release" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const sr = session.project.sample_rate;
    const alloc = testing.allocator;

    const unit = try session.master_fx.insert(alloc, 0, .ott, sr);
    unit.payload.ott.setDepth(0.6);
    unit.payload.ott.setTime(2.0);
    unit.payload.ott.gain_in_db = 3.0;
    unit.payload.ott.gain_out_db = -4.5;
    session.syncMasterChain();

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const units = loaded.master_fx.units.items;
    try testing.expectEqual(@as(usize, 1), units.len);
    const o = units[0].payload.ott;
    try testing.expectApproxEqAbs(@as(f32, 0.6), o.depth(), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 2.0), o.time, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 3.0), o.gain_in_db, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -4.5), o.gain_out_db, 1e-4);
    // Derived from `time` through setTime on load, not stored in the file.
    try testing.expectApproxEqAbs(unit.payload.ott.mb.attack_ms, o.mb.attack_ms, 1e-4);
    try testing.expectApproxEqAbs(unit.payload.ott.mb.release_ms, o.mb.release_ms, 1e-4);
    try testing.expectEqual(@as(usize, 1), loaded.engine.master_chain.slice().len);
}

test "save/load round-trip persists a frequency shifter's shift and mix" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const sr = session.project.sample_rate;
    const alloc = testing.allocator;

    const unit = try session.master_fx.insert(alloc, 0, .freq_shift, sr);
    unit.payload.freq_shift.shift_hz = -350.0;
    unit.payload.freq_shift.mix = 0.65;
    session.syncMasterChain();

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const units = loaded.master_fx.units.items;
    try testing.expectEqual(@as(usize, 1), units.len);
    const f = units[0].payload.freq_shift;
    try testing.expectApproxEqAbs(@as(f32, -350.0), f.shift_hz, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.65), f.mix, 1e-4);
    try testing.expectEqual(@as(usize, 1), loaded.engine.master_chain.slice().len);
}

test "buildSession: arrangement clips and song_mode round-trip" {
    const testing = std.testing;

    // One hit on pad 0's step 0, in the sparse note shape a current file
    // writes (the legacy `pattern` bitmask is read-only since v23).
    const drum_notes = [_]DrumNoteSnap{.{ .pad = 0, .step = 0 }};

    const snap: Snapshot = .{
        .tracks = &.{ .{ .name = "keys" }, .{ .name = "drums" } },
        .racks = &.{
            .{ .label = "synth", .content = .{ .poly_synth = .{} } },
            .{ .label = "drums", .content = .{ .drum_machine = .{ .variants = &.{.{ .step_count = 16, .notes = &drum_notes }} } } },
        },
        .song_mode = true,
        .sections = &.{.{ .tick = 128, .name = "verse" }},
        .arrangement = &.{
            .{ .clips = &.{
                .{ .start_tick = 256, .length_ticks = 128, .content = .{ .melodic = .{ .length_beats = 4.0, .notes = &.{
                    .{ .pitch = 64, .start_beat = 1.0, .duration_beat = 0.5, .velocity = 0.8 },
                } } } },
            } },
            .{ .clips = &.{
                .{ .start_tick = 0, .length_ticks = 128, .content = .{ .drum = .{ .pattern = .{ .step_count = 16, .notes = &drum_notes } } } },
            } },
        },
    };

    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    try testing.expect(session.song_mode);
    try testing.expectEqualStrings("verse", session.project.sections.items[0].name);

    // Melodic clip restored on lane 0.
    const lane0 = session.arrangement.lane(0).?;
    try testing.expectEqual(@as(usize, 1), lane0.clips.items.len);
    const c0 = lane0.clips.items[0];
    try testing.expectEqual(@as(u32, 256), c0.start_tick);
    try testing.expectEqual(@as(usize, 1), c0.content.melodic.notes.len);
    try testing.expectEqual(@as(u7, 64), c0.content.melodic.notes[0].pitch);

    // Drum clip restored on lane 1.
    const lane1 = session.arrangement.lane(1).?;
    try testing.expectEqual(@as(usize, 1), lane1.clips.items.len);
    try testing.expect(lane1.clips.items[0].content.drum.midi[0][0] != null);

    // song_mode = true means the devices were handed their song buffers.
    try testing.expect(session.racks.items[0].pattern_player.?.song_mode);
    try testing.expectEqual(@as(u16, 1), session.racks.items[0].pattern_player.?.song_note_count);
    try testing.expect(session.racks.items[1].instrument.drum_machine.song_mode);
    try testing.expectEqual(@as(u16, 1), session.racks.items[1].instrument.drum_machine.song_clip_count);
}

// zig fmt: off
test "clipToSnap/clipFromSnap round-trip gain/pan automation" {
    const testing = std.testing;
    var clip = ws_arrangement.Clip.initDrum(0, 1, .{
        .midi = try DrumMachine.allocMidi(testing.allocator, 16), .step_count = 16,
    });
    try automation_mod.setPoint(testing.allocator, &clip.automation.gain, 0.0, -6.0);
    try automation_mod.setPoint(testing.allocator, &clip.automation.gain, 2.0, 0.0);
    try automation_mod.setPoint(testing.allocator, &clip.automation.pan, 0.0, -1.0);
    defer clip.deinit(testing.allocator);
    // zig fmt: on

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const snap = try clipToSnap(arena.allocator(), clip);
    try testing.expectEqual(@as(usize, 2), snap.gain_automation.len);
    try testing.expectApproxEqAbs(@as(f32, -6.0), snap.gain_automation[0].value, 1e-6);
    try testing.expectEqual(@as(usize, 1), snap.pan_automation.len);

    var restored = try clipFromSnap(testing.allocator, snap);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), restored.automation.gain.len);
    try testing.expectApproxEqAbs(@as(f64, 0.0), restored.automation.gain[0].beat, 1e-9);
    try testing.expectApproxEqAbs(@as(f32, -6.0), restored.automation.gain[0].value, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.0), restored.automation.gain[1].value, 1e-6);
    try testing.expectEqual(@as(usize, 1), restored.automation.pan.len);
    try testing.expectApproxEqAbs(@as(f32, -1.0), restored.automation.pan[0].value, 1e-6);
}

test "a point's curve shape survives the round-trip" {
    const testing = std.testing;
    var clip = ws_arrangement.Clip.initDrum(0, 1, .{
        .midi = try DrumMachine.allocMidi(testing.allocator, 16),
        .step_count = 16,
    });
    defer clip.deinit(testing.allocator);
    try automation_mod.setPoint(testing.allocator, &clip.automation.gain, 0.0, -6.0);
    try automation_mod.setPoint(testing.allocator, &clip.automation.gain, 1.0, -3.0);
    try automation_mod.setPoint(testing.allocator, &clip.automation.gain, 2.0, 0.0);
    try testing.expect(automation_mod.setCurve(clip.automation.gain, 0.0, .hold));
    try testing.expect(automation_mod.setCurve(clip.automation.gain, 1.0, .ease));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const snap = try clipToSnap(arena.allocator(), clip);
    try testing.expectEqual(persist_types.AutomationCurveSnap.hold, snap.gain_automation[0].curve);
    try testing.expectEqual(persist_types.AutomationCurveSnap.ease, snap.gain_automation[1].curve);
    try testing.expectEqual(persist_types.AutomationCurveSnap.linear, snap.gain_automation[2].curve);

    var restored = try clipFromSnap(testing.allocator, snap);
    defer restored.deinit(testing.allocator);
    try testing.expectEqual(automation_mod.Curve.hold, restored.automation.gain[0].curve);
    try testing.expectEqual(automation_mod.Curve.ease, restored.automation.gain[1].curve);
}

test "automationFromSnap sorts unsorted points and clamps out-of-range values" {
    const testing = std.testing;
    const snaps = [_]AutomationPointSnap{
        .{ .beat = 3.0, .value = 100.0 }, // out of gain range - clamps to 12
        .{ .beat = 1.0, .value = -999.0 }, // clamps to -60
    };
    const pts = try automationFromSnap(testing.allocator, &snaps, -60.0, 12.0);
    defer testing.allocator.free(pts);
    try testing.expectEqual(@as(usize, 2), pts.len);
    try testing.expectApproxEqAbs(@as(f64, 1.0), pts[0].beat, 1e-9);
    try testing.expectApproxEqAbs(@as(f32, -60.0), pts[0].value, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 3.0), pts[1].beat, 1e-9);
    try testing.expectApproxEqAbs(@as(f32, 12.0), pts[1].value, 1e-6);
}

test "clipFromSnap keeps automation points past the clip span where they are" {
    // Pulling them to the end would flatten a whole trailing curve onto one
    // beat and change what the clip sounds like across a reload - see
    // clipFromSnap. Nothing reads a point past the span, so it needs no
    // bounding beyond automationFromSnap's finite/non-negative guarantee.
    var clip = try clipFromSnap(std.testing.allocator, .{
        .length_ticks = 32,
        .gain_automation = &.{ .{ .beat = 99.0, .value = 0.0 }, .{ .beat = -3.0, .value = 0.0 } },
        .synth_param_automation = &.{.{ .param_id = 21, .points = &.{.{ .beat = 99.0, .value = 1000.0 }} }},
    });
    defer clip.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(f64, 0.0), clip.automation.gain[0].beat);
    try std.testing.expectEqual(@as(f64, 99.0), clip.automation.gain[1].beat);
    try std.testing.expectEqual(@as(f64, 99.0), clip.automation.synth_params.items[0].points[0].beat);
}

test "clipFromSnap replaces duplicate synth automation lanes without leaking" {
    var clip = try clipFromSnap(std.testing.allocator, .{
        .synth_param_automation = &.{
            .{ .param_id = 21, .points = &.{.{ .beat = 0.0, .value = 1000.0 }} },
            .{ .param_id = 21, .points = &.{.{ .beat = 0.0, .value = 2000.0 }} },
        },
    });
    defer clip.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), clip.automation.synth_params.items.len);
    try std.testing.expectEqual(@as(f32, 2000.0), clip.automation.synth_params.items[0].points[0].value);
}

test "MIDI tempo points outside project range still load" {
    const snap: Snapshot = .{
        .tempo_bpm = 600,
        .tempo_points = &.{ .{ .beat = 0, .bpm = 600 }, .{ .beat = 8, .bpm = 10 } },
        .tracks = &.{.{ .name = "midi" }},
        .racks = &.{.{ .label = "midi", .content = .empty }},
    };
    var session = try buildSession(std.testing.allocator, &snap);
    defer session.deinit();
    try std.testing.expectEqual(400, session.project.tempo_bpm);
    try std.testing.expectEqual(400, session.project.tempo_points.items[0].bpm);
    try std.testing.expectEqual(20, session.project.tempo_points.items[1].bpm);
}

test "load sanitizes non-finite project, automation, pad, and note fields" {
    const testing = std.testing;
    const nan32 = std.math.nan(f32);
    const nan64 = std.math.nan(f64);

    const snap: Snapshot = .{
        .tempo_bpm = nan64,
        .tracks = &.{.{ .name = "bad", .gain_db = nan32, .pan = nan32 }},
        .racks = &.{.{ .label = "empty", .content = .empty }},
        .groups = &.{.{ .active = true, .name = "bad", .gain_db = nan32 }},
    };
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();
    try testing.expectEqual(@as(f64, 120.0), session.project.tempo_bpm);
    try testing.expectEqual(@as(f32, 0.0), session.project.tracks.items[0].gain_db);
    try testing.expectEqual(@as(f32, 0.0), session.project.tracks.items[0].pan);
    try testing.expectEqual(@as(f32, 0.0), session.groups[0].?.gain_db);

    const points = try automationFromSnap(testing.allocator, &.{.{ .beat = nan64, .value = nan32 }}, -1.0, 1.0);
    defer testing.allocator.free(points);
    try testing.expectEqual(@as(f64, 0.0), points[0].beat);
    try testing.expectEqual(@as(f32, 0.0), points[0].value);

    var pad: Pad = .{ .samples = &.{} };
    applyPadSnap(&pad, .{
        .gain = nan32,
        .pan = nan32,
        .pitch_semitones = nan32,
        .start_norm = nan32,
        .end_norm = nan32,
        .attack_s = nan32,
        .decay_s = nan32,
        .sustain = nan32,
        .release_s = nan32,
    });
    try testing.expectEqual(@as(f32, 1.0), pad.gain);
    try testing.expectEqual(@as(f32, 0.0), pad.pan);
    try testing.expectEqual(@as(f32, 0.0), pad.pitch_semitones);
    try testing.expectEqual(@as(f32, 0.0), pad.start_norm);
    try testing.expectEqual(@as(f32, 1.0), pad.end_norm);
    try testing.expectEqual(@as(f32, 0.001), pad.attack_s);
    try testing.expectEqual(@as(f32, 0.0), pad.decay_s);
    try testing.expectEqual(@as(f32, 1.0), pad.sustain);
    try testing.expectEqual(@as(f32, 0.005), pad.release_s);

    const note = sanitizeNote(.{ .pitch = 60, .start_beat = nan64, .duration_beat = nan64, .velocity = nan32 });
    try testing.expectEqual(@as(f64, 0.0), note.start_beat);
    try testing.expectEqual(@as(f64, 0.0), note.duration_beat);
    try testing.expectEqual(pattern_mod.default_velocity, note.velocity);
    // Default expression is centred, in tune, and uses patch release.
    try testing.expect(note.art.isNeutral());
    // A hand-edited one is pulled back into range rather than reaching a voice.
    const wild = sanitizeNote(.{
        .pitch = 60,
        .start_beat = 0.0,
        .duration_beat = 1.0,
        .pan = -8.0,
        .fine_cents = 400.0,
        .release_scale = 99.0,
    });
    try testing.expectEqual(@as(f32, -1.0), wild.art.pan);
    try testing.expectEqual(@as(f32, 100.0), wild.art.fine_cents);
    try testing.expectEqual(@as(f32, 4.0), wild.art.release_scale);

    var lfo_points: [synth_mod.max_lfo_shape_points]synth_mod.LfoShapePoint = undefined;
    var lfo_count: u8 = 0;
    applyLfoCustomSnap(&lfo_points, &lfo_count, &.{
        .{ .phase = 0.8, .value = nan32 },
        .{ .phase = nan32, .value = 2.0 },
        .{ .phase = 0.2, .value = -2.0 },
    });
    try testing.expectEqual(@as(u8, 3), lfo_count);
    try testing.expectEqual(@as(f32, 0.0), lfo_points[0].phase);
    try testing.expectEqual(@as(f32, 0.2), lfo_points[1].phase);
    try testing.expectEqual(@as(f32, 0.8), lfo_points[2].phase);
    try testing.expectEqual(@as(f32, 0.0), lfo_points[2].value);
}

test "clip load clamps invalid loop, step, and velocity values" {
    const testing = std.testing;
    var melodic = try clipFromSnap(testing.allocator, .{
        .content = .{ .melodic = .{ .length_beats = std.math.nan(f64) } },
    });
    defer melodic.deinit(testing.allocator);
    try testing.expectEqual(@as(f64, 1.0), melodic.content.melodic.length_beats);

    // One hit on pad 0's step 0, whose stored velocity is past the 0-127
    // scale and has to clamp on load.
    var drum = try clipFromSnap(testing.allocator, .{
        .content = .{ .drum = .{ .pattern = .{ .step_count = 0, .notes = &.{.{ .pad = 0, .step = 0, .velocity = 127 }} } } },
    });
    defer drum.deinit(testing.allocator);
    try testing.expectEqual(@as(u16, 8), drum.content.drum.step_count);
    try testing.expectEqual(DrumMachine.vel_full, drum.content.drum.midi[0][0].?.velocity);
}

// zig fmt: off
test "buildSession: filter cutoff automation clamps an out-of-range hand-edited value" {
    const testing = std.testing;
    const snap: Snapshot = .{
        .tracks = &.{.{ .name = "keys" }},
        .racks = &.{.{ .label = "synth", .content = .{ .poly_synth = .{} } }},
        .arrangement = &.{
            .{ .clips = &.{
                .{
                    .content = .{ .melodic = .{ .length_beats = 4.0 } },
                    .synth_param_automation = &.{.{ .param_id = 21, .points = &.{.{ .beat = 0.0, .value = 99_999.0 }} }},
                },
            } },
        },
    };
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();
    const clip = session.arrangement.lane(0).?.clips.items[0];
    try testing.expectApproxEqAbs(@as(f32, 20_000.0), clip.automation.findSynthParam(0, 21).?[0].value, 1e-6);
}
// zig fmt: on

test "buildSession: drum variant bank round-trips; v2 files get one variant" {
    const testing = std.testing;

    // zig fmt: off
    // Two variants, B active, with a note past each step count that the
    // loader must drop.
    const variants = [_]VariantSnap{
        .{ .step_count = 16, .notes = &.{
            .{ .pad = 0, .step = 0 },
            .{ .pad = 0, .step = 20 }, // step 20 is past 16 steps - stray
        } },
        .{ .step_count = 32, .notes = &.{ .{ .pad = 2, .step = 31 } } },
    };
    const snap: Snapshot = .{
        .tracks = &.{.{ .name = "drums" }},
        .racks = &.{.{
            .label = "drums",
            .content = .{ .drum_machine = .{ .variants = &variants, .variant = 1 } },
        }},
    };
    // zig fmt: on

    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    const dm = &session.racks.items[0].instrument.drum_machine;
    try testing.expectEqual(@as(u8, 2), dm.variant_count);
    try testing.expectEqual(@as(u8, 1), dm.variant);
    try testing.expectEqual(@as(u16, 256), dm.step_count);
    try testing.expect(dm.stepActive(2, 248)); // live = variant B
    dm.selectVariant(0);
    try testing.expectEqual(@as(u16, 128), dm.step_count);
    try testing.expect(dm.stepActive(0, 0));
    try testing.expect(!dm.stepActive(0, 20)); // stray bit was masked

    // A bank-less drum snap is not a shape this build can write.
    try testing.expectError(error.MalformedProject, buildSession(testing.allocator, &.{
        .tracks = &.{.{ .name = "drums" }},
        .racks = &.{.{ .label = "drums", .content = .{ .drum_machine = .{} } }},
    }));
}

fn buildVariantBanksForAllocationTest(allocator: std.mem.Allocator) !void {
    const variants = [_]VariantSnap{ .{}, .{ .step_count = 32 }, .{ .step_count = 64 } };
    const snap: Snapshot = .{
        .tracks = &.{.{ .name = "drums" }},
        .racks = &.{.{ .label = "drums", .content = .{ .drum_machine = .{ .variants = &variants } } }},
    };
    var session = try buildSession(allocator, &snap);
    session.deinit();
}

test "buildSession cleans partial variant banks after allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, buildVariantBanksForAllocationTest, .{});
}

test "buildSession: time signature lands in project and transport" {
    const testing = std.testing;
    const snap: Snapshot = .{
        .beats_per_bar = 3,
        .tracks = &.{.{ .name = "t" }},
        .racks = &.{.{ .label = "t", .content = .empty }},
    };
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();
    try testing.expectEqual(@as(u8, 3), session.project.beats_per_bar);
    try testing.expectEqual(@as(u8, 3), session.engine.transport.time_signature.beats_per_bar);
}

test "buildSession: a 64-step pattern round-trips bit 63 without truncation" {
    const testing = std.testing;
    const variants = [_]VariantSnap{.{
        .step_count = 64,
        .notes = &.{.{ .pad = 0, .step = 63 }},
    }};
    const snap: Snapshot = .{
        .tracks = &.{.{ .name = "drums" }},
        .racks = &.{.{
            .label = "drums",
            .content = .{ .drum_machine = .{ .variants = &variants, .variant = 0 } },
        }},
    };
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    const dm = &session.racks.items[0].instrument.drum_machine;
    try testing.expectEqual(@as(u16, 512), dm.step_count);
    try testing.expect(dm.stepActive(0, 504));
}

test "buildSession: groups round-trip name, FX chain, and track membership" {
    const testing = std.testing;

    var groups: [engine_mod.max_groups]GroupSnap = [_]GroupSnap{.{}} ** engine_mod.max_groups;
    groups[2] = .{
        .active = true,
        .name = "drum bus",
        .fx_chain = &.{.{ .content = .{ .comp = .{ .threshold_db = -12.0 } } }},
        .gain_db = -6.0206, // linear 0.5
        .folded = true,
    };
    const snap: Snapshot = .{
        .tracks = &.{
            .{ .name = "kick", .group = 2 },
            .{ .name = "lead" }, // ungrouped
        },
        .racks = &.{
            .{ .label = "kick", .content = .empty },
            .{ .label = "lead", .content = .empty },
        },
        .groups = &groups,
    };
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    try testing.expectEqualStrings("drum bus", session.groups[2].?.name);
    try testing.expectEqual(@as(usize, 1), session.groups[2].?.fx.units.items.len);
    try testing.expect(session.engine.groups[2].active);
    try testing.expectEqual(@as(usize, 1), session.engine.groups[2].chain.slice().len);

    try testing.expectEqual(@as(?u8, 2), session.project.tracks.items[0].group);
    try testing.expectEqual(@as(?u8, null), session.project.tracks.items[1].group);
    try testing.expectEqual(@as(?u8, 2), session.engine.trackAt(0).*.group);

    // Unused slots (0, 1, 3..) stay unloaded - no phantom groups.
    try testing.expect(session.groups[0] == null);
    try testing.expect(!session.engine.groups[0].active);

    // Tracks-view fold state survives the trip (UI-only, engine never sees it).
    try testing.expect(session.groups[2].?.folded);

    // The bus fader restores too. Engine-side it travels as a queued
    // command (same as track gain), so drain one block first.
    try testing.expectApproxEqAbs(@as(f32, -6.0206), session.groups[2].?.gain_db, 1e-4);
    var block: [256]f32 = undefined;
    session.engine.process(&block);
    try testing.expectApproxEqAbs(@as(f32, 0.5), session.engine.groups[2].gain, 1e-4);
}

test "buildSession: a track referencing a slot the file never marked active loads ungrouped" {
    const testing = std.testing;
    const snap: Snapshot = .{
        .tracks = &.{.{ .name = "t", .group = 5 }}, // groups is empty - slot 5 was never active
        .racks = &.{.{ .label = "t", .content = .empty }},
    };
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();
    try testing.expectEqual(@as(?u8, null), session.project.tracks.items[0].group);
}

test "buildSession frees loaded mixer effects when a group plugin fails to load" {
    const snap: Snapshot = .{
        .tracks = &.{.{ .name = "track" }},
        .racks = &.{.{ .label = "track", .content = .empty }},
        .master_fx_chain = &.{.{ .content = .{ .delay = .{} } }},
        .groups = &.{.{
            .active = true,
            .name = "bus",
            .fx_chain = &.{
                .{ .content = .{ .comp = .{} } },
                .{ .content = .{ .vst3 = .{} } },
            },
        }},
    };
    try std.testing.expectError(error.MalformedProject, buildSession(std.testing.allocator, &snap));
}

test "buildSession frees earlier mix automation on an invalid send" {
    const snap: Snapshot = .{
        .tracks = &.{.{ .name = "track" }},
        .racks = &.{.{ .label = "track", .content = .empty }},
        .mix_automation = &.{
            .{ .target = .master_gain, .points = &.{.{ .beat = 2, .value = -6 }} },
            .{ .target = .{ .send_level = .{ .track = 1, .slot = 0 } } },
        },
    };
    try std.testing.expectError(error.MalformedProject, buildSession(std.testing.allocator, &snap));
}

test "buildSession restores independent mix automation lanes" {
    const testing = std.testing;
    const snap: Snapshot = .{
        .tracks = &.{.{ .name = "track" }},
        .racks = &.{.{ .label = "track", .content = .empty }},
        .mix_automation = &.{
            .{ .target = .master_gain, .points = &.{.{ .beat = 2, .value = -6 }} },
            .{ .target = .{ .send_level = .{ .track = 0, .slot = 1 } }, .points = &.{.{ .beat = 3, .value = -12, .curve = .hold }} },
        },
    };
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    try testing.expectEqual(@as(usize, 2), session.mix_automation.items.len);
    try testing.expectApproxEqAbs(@as(f32, -6), session.mix_automation.items[0].points[0].value, 1e-6);
    try testing.expectEqual(automation_mod.Curve.hold, session.mix_automation.items[1].points[0].curve);
    try testing.expect(!session.song_mode);
    try testing.expectEqual(@as(?f32, types.dbToGain(-6)), session.engine.master_gain_automation.valueAt(2));
    try testing.expectEqual(@as(?f32, types.dbToGain(-12)), session.engine.automation[0].sends[1].valueAt(3));
}

test "choke groups round-trip through DrumSnap" {
    const testing = std.testing;

    var groups = [_]u8{0} ** DrumMachine.max_pads;
    groups[2] = 1;
    groups[3] = 1;
    const snap: Snapshot = .{
        .tracks = &.{.{ .name = "drums" }},
        .racks = &.{.{
            .label = "drums",
            .content = .{ .drum_machine = .{ .variants = &.{.{}}, .choke_group = &groups } },
        }},
    };
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();
    const dm = &session.racks.items[0].instrument.drum_machine;
    try testing.expectEqual(@as(u8, 1), dm.choke_group[2]);
    try testing.expectEqual(@as(u8, 1), dm.choke_group[3]);
    try testing.expectEqual(@as(u8, 0), dm.choke_group[0]);
}

test "clip snapshots carry the drum variant label" {
    const testing = std.testing;

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .drum_machine);
    const dm = &session.racks.items[0].instrument.drum_machine;
    _ = dm.addVariant(); // B active
    try session.stampClip(0, 0);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cs = try clipToSnap(arena.allocator(), session.arrangement.lane(0).?.clips.items[0]);
    try testing.expectEqual(@as(u8, 1), cs.content.drum.variant);

    var clip = try clipFromSnap(testing.allocator, cs);
    defer clip.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 1), clip.content.drum.variant);
}

test "buildSession: rejects malformed and future files" {
    const testing = std.testing;

    // Newer file version than this build understands.
    try testing.expectError(error.UnsupportedVersion, buildSession(testing.allocator, &.{
        .version = file_version + 1,
        .tracks = &.{.{ .name = "a" }},
        .racks = &.{.{ .label = "e", .content = .empty }},
    }));

    // Track/rack count mismatch.
    try testing.expectError(error.MalformedProject, buildSession(testing.allocator, &.{
        .tracks = &.{ .{ .name = "a" }, .{ .name = "b" } },
        .racks = &.{.{ .label = "e", .content = .empty }},
    }));

    // Matched but empty: breaks the at-least-one-track invariant every
    // view relies on.
    try testing.expectError(error.MalformedProject, buildSession(testing.allocator, &.{
        .tracks = &.{},
        .racks = &.{},
    }));

    // The engine has a fixed track bank. Reject an oversized matched pair
    // before dereferencing its elements or allocating an engine.
    const too_many_tracks: []const TrackSnap = @as(
        [*]const TrackSnap,
        @ptrFromInt(@alignOf(TrackSnap)),
    )[0 .. engine_mod.max_tracks + 1];
    const too_many_racks: []const RackSnap = @as(
        [*]const RackSnap,
        @ptrFromInt(@alignOf(RackSnap)),
    )[0 .. engine_mod.max_tracks + 1];
    try testing.expectError(error.MalformedProject, buildSession(testing.allocator, &.{
        .tracks = too_many_tracks,
        .racks = too_many_racks,
    }));

    // Nonsense sample rate.
    try testing.expectError(error.InvalidSampleRate, buildSession(testing.allocator, &.{
        .sample_rate = 0,
        .tracks = &.{.{ .name = "a" }},
        .racks = &.{.{ .label = "e", .content = .empty }},
    }));

    // Clip spans must be non-empty and fit the u32 bar timeline.
    try testing.expectError(error.MalformedProject, buildSession(testing.allocator, &.{
        .tracks = &.{.{ .name = "a" }},
        .racks = &.{.{ .label = "e", .content = .empty }},
        .arrangement = &.{.{ .clips = &.{.{ .start_tick = 1, .length_ticks = 0 }} }},
    }));
    try testing.expectError(error.MalformedProject, buildSession(testing.allocator, &.{
        .tracks = &.{.{ .name = "a" }},
        .racks = &.{.{ .label = "e", .content = .empty }},
        .arrangement = &.{.{ .clips = &.{.{ .start_tick = std.math.maxInt(u32), .length_ticks = 1 }} }},
    }));
    try testing.expectError(error.MalformedProject, buildSession(testing.allocator, &.{
        .tracks = &.{.{ .name = "a" }},
        .racks = &.{.{ .label = "e", .content = .empty }},
        .arrangement = &.{.{ .clips = &.{.{
            .start_tick = std.math.maxInt(u32) - 1,
            .length_ticks = 2,
        }} }},
    }));
}

test "generic FX snapshot loading ignores non-finite fields" {
    const nan = std.math.nan(f32);

    var gate = Gate.init(48_000);
    const gate_before = gate;
    applySnapToDevice(&gate, GateSnap{ .threshold_db = nan, .attack_ms = nan, .release_ms = nan });
    try std.testing.expectEqual(gate_before.threshold_db, gate.threshold_db);
    try std.testing.expectEqual(gate_before.attack_ms, gate.attack_ms);
    try std.testing.expectEqual(gate_before.release_ms, gate.release_ms);

    var sat: Saturator = .{};
    const sat_before = sat;
    applySnapToDevice(&sat, SatSnap{ .drive_db = nan, .out_db = nan, .mix = nan });
    try std.testing.expectEqual(sat_before.drive_db, sat.drive_db);
    try std.testing.expectEqual(sat_before.out_db, sat.out_db);
    try std.testing.expectEqual(sat_before.mix, sat.mix);

    var crush: Crusher = .{};
    const crush_before = crush;
    applySnapToDevice(&crush, CrushSnap{ .bits = nan, .downsample = nan, .mix = nan });
    try std.testing.expectEqual(crush_before.bits, crush.bits);
    try std.testing.expectEqual(crush_before.downsample, crush.downsample);
    try std.testing.expectEqual(crush_before.mix, crush.mix);

    var phaser = Phaser.init(48_000);
    const phaser_before = phaser;
    applySnapToDevice(&phaser, PhaserSnap{ .rate_hz = nan, .depth = nan, .feedback = nan, .mix = nan });
    try std.testing.expectEqual(phaser_before.rate_hz, phaser.rate_hz);
    try std.testing.expectEqual(phaser_before.depth, phaser.depth);
    try std.testing.expectEqual(phaser_before.feedback, phaser.feedback);
    try std.testing.expectEqual(phaser_before.mix, phaser.mix);
}

test "plugin snapshot rejects CLAP effects without a saved id before loading a default" {
    const sandbox = &@import("plugin_host/bridge.zig").sandbox_enabled;
    const saved = sandbox.swap(false, .acq_rel);
    defer sandbox.store(saved, .release);

    var fx: Fx = .{};
    defer fx.deinit(std.testing.allocator);
    try std.testing.expectError(error.MalformedProject, applyFxChain(std.testing.allocator, &fx, &.{
        .{ .content = .{ .clap = .{ .path = "missing.clap" } } },
    }, 48_000, null));
}

test "FX snapshot loading clamps in-range, not just finite" {
    const testing = std.testing;
    var fx: Fx = .{};
    defer fx.deinit(testing.allocator);
    // A hand-edited file's finite-but-absurd values used to land raw. Filter
    // `mode` is the sharp one: the FX editor renders it as `@as(u2, ...)`, so
    // anything past 3 aborted the frontend on the next draw.
    try applyFxChain(testing.allocator, &fx, &.{
        .{ .content = .{ .filter = .{ .mode = 9.0, .cutoff_hz = 1e9, .resonance = -5.0 } } },
        .{ .content = .{ .utility = .{ .gain_db = 500.0 } } },
    }, 48_000, null);

    const filter = &fx.units.items[0].payload.filter;
    try testing.expect(filter.mode >= 0.0 and filter.mode <= 2.0);
    try testing.expect(filter.cutoff_hz <= 20_000.0);
    try testing.expect(filter.resonance >= 0.1);
    try testing.expect(fx.units.items[1].payload.utility.gain_db <= 24.0);
}

test "specialized FX snapshot loading ignores non-finite fields" {
    const testing = std.testing;
    const nan = std.math.nan(f32);
    var fx: Fx = .{};
    defer fx.deinit(testing.allocator);
    try applyFxChain(testing.allocator, &fx, &.{
        .{ .content = .{ .comp = .{ .threshold_db = nan, .ratio = nan, .attack_ms = nan, .release_ms = nan, .makeup_db = nan } } },
        .{ .content = .{ .mb_comp = .{
            .xover_lo_hz = nan,
            .xover_hi_hz = nan,
            .attack_ms = nan,
            .release_ms = nan,
            .mix = nan,
            .low_threshold_db = nan,
            .low_ratio = nan,
            .low_makeup_db = nan,
            .mid_threshold_db = nan,
            .mid_ratio = nan,
            .mid_makeup_db = nan,
            .high_threshold_db = nan,
            .high_ratio = nan,
            .high_makeup_db = nan,
        } } },
        .{ .content = .{ .ott = .{ .depth = nan, .time = nan, .gain_in_db = nan, .gain_out_db = nan } } },
        .{ .content = .{ .delay = .{ .time_s = nan, .feedback = nan, .mix = nan } } },
        .{ .content = .{ .crossover = .{
            .xover_lo_hz = nan,
            .xover_hi_hz = nan,
            .low_gain_db = nan,
            .mid_gain_db = nan,
            .high_gain_db = nan,
            .low_solo = nan,
            .mid_solo = nan,
            .high_solo = nan,
        } } },
    }, 48_000, null);

    const comp = &fx.units.items[0].payload.comp;
    try testing.expect(std.math.isFinite(comp.threshold_db));
    try testing.expect(std.math.isFinite(comp.ratio));
    try testing.expect(std.math.isFinite(comp.attack_ms));
    try testing.expect(std.math.isFinite(comp.release_ms));
    try testing.expect(std.math.isFinite(comp.makeup_db));

    const mb = &fx.units.items[1].payload.mb_comp;
    try testing.expect(std.math.isFinite(mb.xover_lo_hz));
    try testing.expect(std.math.isFinite(mb.xover_hi_hz));
    try testing.expect(std.math.isFinite(mb.attack_ms));
    try testing.expect(std.math.isFinite(mb.release_ms));
    try testing.expect(std.math.isFinite(mb.mix));
    for (mb.bands) |band| {
        try testing.expect(std.math.isFinite(band.threshold_db));
        try testing.expect(std.math.isFinite(band.ratio));
        try testing.expect(std.math.isFinite(band.makeup_db));
    }

    const ott = &fx.units.items[2].payload.ott;
    try testing.expect(std.math.isFinite(ott.depth()));
    try testing.expect(std.math.isFinite(ott.time));
    try testing.expect(std.math.isFinite(ott.gain_in_db));
    try testing.expect(std.math.isFinite(ott.gain_out_db));

    const delay = &fx.units.items[3].payload.delay;
    try testing.expect(std.math.isFinite(delay.time_s));
    try testing.expect(std.math.isFinite(delay.feedback));
    try testing.expect(std.math.isFinite(delay.mix));

    // Crossover used to assign its gains and solos straight from the snap,
    // the only FX case with no finite guard - and `clampDeviceParams` can't
    // repair it, since `fx_params.setParamAbsolute` drops non-finite input.
    const xover = &fx.units.items[4].payload.crossover;
    try testing.expect(std.math.isFinite(xover.xover_lo_hz));
    try testing.expect(std.math.isFinite(xover.xover_hi_hz));
    try testing.expect(std.math.isFinite(xover.low_gain_db));
    try testing.expect(std.math.isFinite(xover.mid_gain_db));
    try testing.expect(std.math.isFinite(xover.high_gain_db));
    try testing.expect(std.math.isFinite(xover.low_solo));
    try testing.expect(std.math.isFinite(xover.mid_solo));
    try testing.expect(std.math.isFinite(xover.high_solo));
}

test "buildSession: clamps out-of-range pad and note values" {
    const testing = std.testing;

    const snap: Snapshot = .{
        .tracks = &.{.{ .name = "drums" }},
        .racks = &.{.{
            .label = "drums",
            .content = .{
                .drum_machine = .{
                    .variants = &.{.{}},
                    .pads = blk: {
                        var ps = [_]PadSnap{.{}} ** DrumMachine.max_pads;
                        // end < start and both far out of range.
                        ps[0] = .{ .used = true, .start_norm = 7.0, .end_norm = -3.0, .gain = 99.0 };
                        break :blk &ps;
                    },
                },
            },
        }},
    };

    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    const pad = &session.racks.items[0].instrument.drum_machine.pads[0].?.pad;
    try testing.expect(pad.start_norm < pad.end_norm);
    try testing.expect(pad.gain <= 2.0);
    // The invariant adjustParam relies on: clamp bounds stay ordered.
    session.racks.items[0].instrument.drum_machine.adjustParam(DrumMachine.paramId(0, 0), 1);
    session.racks.items[0].instrument.drum_machine.adjustParam(DrumMachine.paramId(0, 1), -1);
}

test "save/load keeps melodic loops shorter than a beat" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    session.project.beats_per_bar = 1;
    session.project.meter_denominator = 8;
    try session.setInstrument(0, .poly_synth);
    const pp = &session.racks.items[0].pattern_player.?;
    pp.length_beats = session.project.quarterBeatsPerBar();
    pp.addNote(.{ .pitch = 60, .start_beat = 0, .duration_beat = 0.25 });
    try session.stampClip(0, 0);

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    try testing.expectEqual(0.5, loaded.racks.items[0].pattern_player.?.length_beats);
    try testing.expectEqual(0.5, loaded.arrangement.lane(0).?.clips.items[0].content.melodic.length_beats);
}

test "buildSession: clamps a zero or negative pattern loop length" {
    const testing = std.testing;

    const snap: Snapshot = .{
        .tracks = &.{ .{ .name = "lead" }, .{ .name = "keys" } },
        .racks = &.{
            .{ .label = "synth", .content = .{ .poly_synth = .{ .pattern = .{ .length_beats = 0.0 } } } },
            .{ .label = "sampler", .content = .{ .sampler = .{ .pattern = .{ .length_beats = -8.0 } } } },
        },
    };

    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    // A hand-edited zero/negative loop length breaks the piano roll's step
    // math (steps - 1 underflow) and the playback wrap - same clamp the
    // clip loader already applies.
    try testing.expectEqual(@as(f64, 1.0), session.racks.items[0].pattern_player.?.length_beats);
    try testing.expectEqual(@as(f64, 1.0), session.racks.items[1].pattern_player.?.length_beats);
}

test "buildSession: track color round-trips and clamps out-of-range values" {
    const testing = std.testing;

    const snap: Snapshot = .{
        .tracks = &.{
            .{ .name = "lead", .color = 3 },
            .{ .name = "bass", .color = 255 }, // hand-edited, past the palette
        },
        .racks = &.{ .{ .label = "empty", .content = .empty }, .{ .label = "empty", .content = .empty } },
    };

    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    try testing.expectEqual(@as(u8, 3), session.project.tracks.items[0].color);
    try testing.expectEqual(@as(u8, 16), session.project.tracks.items[1].color);
}

test "buildSession: empty and sampler racks round-trip" {
    const testing = std.testing;

    const snap: Snapshot = .{
        .tracks = &.{ .{ .name = "blank" }, .{ .name = "keys" } },
        .racks = &.{
            .{ .label = "empty", .content = .empty },
            .{
                .label = "sampler",
                .content = .{ .sampler = .{
                    .pad = .{ .pitch_semitones = 3.0, .gain = 0.8, .reverse = true },
                    .root_note = 48,
                    .mono = true,
                    .pattern = .{
                        .notes = &.{.{ .pitch = 64, .start_beat = 0.0, .duration_beat = 0.5, .velocity = 0.7 }},
                        .length_beats = 2.0,
                        .swing = 68.0,
                    },
                } },
            },
        },
    };

    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    try testing.expectEqual(std.meta.Tag(@import("rack.zig").Instrument).empty, std.meta.activeTag(session.racks.items[0].instrument));
    try testing.expect(session.racks.items[0].pattern_player == null);

    const smp = &session.racks.items[1].instrument.sampler;
    try testing.expectApproxEqAbs(@as(f32, 3.0), smp.pad.pitch_semitones, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.8), smp.pad.gain, 1e-4);
    try testing.expect(smp.pad.reverse);
    try testing.expectEqual(@as(u7, 48), smp.root_note);
    try testing.expect(smp.mono);

    const pp = &session.racks.items[1].pattern_player.?;
    try testing.expectEqual(@as(u16, 1), pp.note_count);
    try testing.expectEqual(@as(u7, 64), pp.notes[0].pitch);
    try testing.expectApproxEqAbs(@as(f64, 2.0), pp.length_beats, 1e-9);
    try testing.expectApproxEqAbs(@as(f32, 68.0), pp.swing.load(.monotonic), 1e-6);
}

test "buildSession clamps malformed synth params from a hand-edited file" {
    const testing = std.testing;

    const snap: Snapshot = .{
        .tracks = &.{.{ .name = "lead" }},
        .racks = &.{
            .{
                .label = "synth",
                .content = .{ .poly_synth = .{
                    .unison = 255,
                    .osc_b_unison = 0,
                    .gain = 999.0,
                    .filter_cutoff = -500.0,
                    .attack_s = -1.0,
                    .sustain = 5.0,
                    .warp_amount = -50.0,
                    .osc_b_warp_amount = 50.0,
                    .lfo_rate_hz = 0.0,
                    .pattern = .{ .swing = 999.0 },
                } },
            },
        },
    };

    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();

    const s = &session.racks.items[0].instrument.poly_synth;
    try testing.expect(s.unison >= 1 and s.unison <= 16);
    try testing.expect(s.osc_b_unison >= 1 and s.osc_b_unison <= 16);
    try testing.expect(s.gain >= 0.01 and s.gain <= 1.0);
    try testing.expect(s.filter_cutoff >= 20.0 and s.filter_cutoff <= 20_000.0);
    try testing.expect(s.attack_s >= 0.001);
    try testing.expect(s.sustain <= 1.0);
    try testing.expectEqual(@as(f32, 0.0), s.warp_amount);
    try testing.expectEqual(@as(f32, 8.0), s.osc_b_warp_amount);
    try testing.expect(s.lfo_rate_hz >= 0.01);

    const pp = &session.racks.items[0].pattern_player.?;
    try testing.expectApproxEqAbs(PatternPlayer.swing_max, pp.swing.load(.monotonic), 1e-6);
}

// 16-bit round-trip quantisation error bound - the cache stores FLAC now,
// but at the same depth, so the bound is unchanged.
const wav_eps: f32 = 1.0 / 32768.0 + 1e-6;

test "save/load round-trip persists user-loaded drum pad samples" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .drum_machine);
    const dm = &session.racks.items[0].instrument.drum_machine;

    try dm.loadKitVariant(drum_kit.byName("digital").?); // fresh machines are blank

    // Emulate :load - user audio on pad 3, with a tweaked param.
    const clip = try testing.allocator.dupe(f32, &[_]f32{ 0.5, -0.5, 0.25, -0.125 });
    dm.setPadSamples(3, clip, "usr");
    dm.pads[3].?.pad.user_sample = true;
    dm.pads[3].?.pad.pitch_semitones = 5.0;

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    const ldm = &loaded.racks.items[0].instrument.drum_machine;
    const pad = &ldm.pads[3].?.pad;
    try testing.expect(pad.user_sample);
    try testing.expectEqualStrings("usr", ldm.padName(3));
    try testing.expectEqual(@as(usize, 4), pad.samples.len);
    try testing.expectApproxEqAbs(@as(f32, 0.5), pad.samples[0], wav_eps);
    try testing.expectApproxEqAbs(@as(f32, -0.125), pad.samples[3], wav_eps);
    // Params applied by buildSession survive loadPadWav's sample swap.
    try testing.expectApproxEqAbs(@as(f32, 5.0), pad.pitch_semitones, 1e-4);
    // Shipped-kit pads stay shipped: no cache ref, no flag.
    try testing.expect(!ldm.pads[0].?.pad.user_sample);
}

test "mixed factory hits survive save/load on a kit pad and an empty bank" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .drum_machine);
    const dm = &session.racks.items[0].instrument.drum_machine;
    try dm.loadKitVariant(drum_kit.byName("analog").?);
    const names = [_][]const u8{ "trap-kick", "percussion-timbale-lo" };
    const pads = [_]u8{ 0, 63 };
    for (pads, names) |idx, name| {
        for (drum_kit.hits) |hit| {
            if (std.mem.eql(u8, name, hit.name)) {
                try dm.loadFactoryHit(idx, hit);
                break;
            }
        } else return error.MissingHit;
    }

    var loaded = try testRoundTrip(&session, try project_path.get());
    defer loaded.deinit();
    const restored = &loaded.racks.items[0].instrument.drum_machine;
    try testing.expectEqualStrings("analog", restored.kit);
    try testing.expect(!restored.pads[1].?.pad.user_sample);
    for (pads, names) |idx, name| {
        const before = &dm.pads[idx].?.pad;
        const after = &restored.pads[idx].?.pad;
        try testing.expectEqualStrings(name, restored.padName(idx));
        try testing.expectEqual(before.gain, after.gain);
        try testing.expectEqual(before.samples.len, after.samples.len);
        for (before.samples, after.samples) |a, b| try testing.expectApproxEqAbs(a, b, wav_eps);
    }
}

/// Byte offset of a saved project's snapshot section. It equals the header
/// length exactly when the file carries no audio cache at all, so the
/// difference is the size of every blob the save wrote.
fn testCacheBytes(path: []const u8) !u64 {
    const testing = std.testing;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(64 * 1024 * 1024));
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, &persist_types.bundle_magic, bytes[0..persist_types.bundle_magic.len]);
    const snap_offset = std.mem.readInt(u64, bytes[persist_types.bundle_magic.len..][0..8], .little);
    return snap_offset - persist_types.bundle_header_len;
}

test "save doesn't accumulate stale audio when a sample moves pads" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .drum_machine);
    const dm = &session.racks.items[0].instrument.drum_machine;

    const clip = try testing.allocator.dupe(f32, &[_]f32{ 0.5, -0.5 });
    dm.setPadSamples(3, clip, "usr");
    dm.pads[3].?.pad.user_sample = true;
    try save(testing.allocator, &session, testing.io, wsj_path);
    const one_sample_bytes = try testCacheBytes(wsj_path);
    try testing.expect(one_sample_bytes > 0);

    // Same audio, now loaded onto pad 5 instead - pad 3 no longer exports.
    const clip2 = try testing.allocator.dupe(f32, &[_]f32{ 0.5, -0.5 });
    dm.setPadSamples(5, clip2, "usr");
    dm.pads[5].?.pad.user_sample = true;
    dm.pads[3].?.pad.user_sample = false;
    try save(testing.allocator, &session, testing.io, wsj_path);

    // The cache is rewritten whole, so the pad-3 blob is simply not in the
    // new file - one sample's worth of audio, not two.
    try testing.expectEqual(one_sample_bytes, try testCacheBytes(wsj_path));
    var loaded = try load(testing.allocator, testing.io, wsj_path);
    defer loaded.deinit();
    const ldm = &loaded.racks.items[0].instrument.drum_machine;
    try testing.expect(ldm.pads[5].?.pad.user_sample);
    try testing.expect(ldm.pads[3] == null or !ldm.pads[3].?.pad.user_sample);
}

// The whole point of holding sample audio inside the .wsj: the file is the
// project, so moving it somewhere else can't strand its audio.
test "a project's samples survive the file being moved on its own" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .drum_machine);
    const dm = &session.racks.items[0].instrument.drum_machine;
    const clip = try testing.allocator.dupe(f32, &[_]f32{ 0.5, -0.5, 0.25, -0.25 });
    dm.setPadSamples(2, clip, "usr");
    dm.pads[2].?.pad.user_sample = true;
    try save(testing.allocator, &session, testing.io, wsj_path);

    var moved_buf: [80]u8 = undefined;
    const moved_dir = try std.fmt.bufPrint(&moved_buf, ".zig-cache/tmp/{s}/elsewhere", .{&project_path.tmp.sub_path});
    try std.Io.Dir.cwd().createDirPath(testing.io, moved_dir);
    var moved_path_buf: [96]u8 = undefined;
    const moved_path = try std.fmt.bufPrint(&moved_path_buf, "{s}/renamed.wsj", .{moved_dir});
    try std.Io.Dir.cwd().rename(wsj_path, std.Io.Dir.cwd(), moved_path, testing.io);

    var loaded = try load(testing.allocator, testing.io, moved_path);
    defer loaded.deinit();
    const pad = &loaded.racks.items[0].instrument.drum_machine.pads[2].?.pad;
    try testing.expect(pad.user_sample);
    try testing.expectEqual(@as(usize, 4), pad.samples.len);
    try testing.expectApproxEqAbs(@as(f32, 0.5), pad.samples[0], wav_eps);
    try testing.expectApproxEqAbs(@as(f32, -0.25), pad.samples[3], wav_eps);
}

test "save/load keeps factory hits after splitting drums into samplers" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .drum_machine);
    const dm = &session.racks.items[0].instrument.drum_machine;
    try dm.loadKitVariant(drum_kit.byName("digital").?);
    dm.toggleStep(0, 0);
    const count = try session.splitDrumTrack(0);

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    try testing.expectEqual(count, loaded.racks.items.len);
    for (session.racks.items, loaded.racks.items) |before, after| {
        const samples = before.instrument.sampler.pad.samples;
        const restored = after.instrument.sampler.pad.samples;
        try testing.expect(samples.len > 0);
        try testing.expectEqual(samples.len, restored.len);
        for (samples, restored) |a, b| {
            try testing.expectApproxEqAbs(std.math.clamp(a, -1, 1), b, 0.0001);
        }
    }
}

test "save/load round-trip regenerates the kit rather than shipping its audio" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .drum_machine);
    const dm = &session.racks.items[0].instrument.drum_machine;
    try dm.loadKitVariant(drum_kit.byName("boombap").?);
    dm.pads[0].?.pad.pitch_semitones = -2.0;

    try save(testing.allocator, &session, testing.io, wsj_path);
    // Generated audio is never user audio, so none of it reaches the cache.
    try testing.expectEqual(@as(u64, 0), try testCacheBytes(wsj_path));

    var loaded = try load(testing.allocator, testing.io, wsj_path);
    defer loaded.deinit();
    const ldm = &loaded.racks.items[0].instrument.drum_machine;
    try testing.expectEqualStrings("boombap", ldm.kit);
    try testing.expect(ldm.pads[0].?.pad.samples.len > 0); // regenerated, not silent
    try testing.expectEqualStrings("kick", ldm.padName(0));
    // The file still wins on params.
    try testing.expectApproxEqAbs(@as(f32, -2.0), ldm.pads[0].?.pad.pitch_semitones, 1e-4);

    // A machine left on the blank "init" kit reloads blank.
    try dm.loadKitVariant(drum_kit.byName("init").?);
    try save(testing.allocator, &session, testing.io, wsj_path);
    var blank = try load(testing.allocator, testing.io, wsj_path);
    defer blank.deinit();
    const bdm = &blank.racks.items[0].instrument.drum_machine;
    for (0..8) |p| try testing.expectEqualStrings("empty", bdm.padName(@intCast(p)));
}

test "save/load round-trip persists a pad rename with no sample change" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .drum_machine);
    const dm = &session.racks.items[0].instrument.drum_machine;
    try dm.loadKitVariant(drum_kit.byName("digital").?); // fresh machines are blank

    // A plain :rename - no new sample, still the generated kick sample.
    dm.pads[0].?.rename("808");
    try testing.expectEqualStrings("kick-2", dm.padName(1)); // untouched pad unaffected

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    const ldm = &loaded.racks.items[0].instrument.drum_machine;
    try testing.expectEqualStrings("808", ldm.padName(0));
    try testing.expectEqualStrings("kick-2", ldm.padName(1));
    // Still the shipped-kit sample - renaming alone doesn't flag user_sample.
    try testing.expect(!ldm.pads[0].?.pad.user_sample);
}

test "save/load round-trip persists a user-loaded sampler clip" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .sampler);
    const s = &session.racks.items[0].instrument.sampler;

    // Emulate :load - swap the generated clip for user audio.
    testing.allocator.free(s.pad.samples);
    s.pad.samples = try testing.allocator.dupe(f32, &[_]f32{ 0.25, -0.25 });
    s.rename("vox");
    s.pad.user_sample = true;
    s.pad.gain = 0.8;

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    const ls = &loaded.racks.items[0].instrument.sampler;
    try testing.expect(ls.pad.user_sample);
    try testing.expectEqualStrings("vox", pad_mod.trimmedName(&ls.pad.name));
    try testing.expectEqual(@as(usize, 2), ls.pad.samples.len);
    try testing.expectApproxEqAbs(@as(f32, 0.25), ls.pad.samples[0], wav_eps);
    try testing.expectApproxEqAbs(@as(f32, 0.8), ls.pad.gain, 1e-4);
}

test "save/load publishes rendered loops in pattern mode" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .audio);
    session.racks.items[0].rendered_loop = true;
    const id = try session.project.addAudioSource("frozen", session.project.sample_rate, 1, &.{ 0.25, -0.25 });
    try session.arrangement.lane(0).?.place(testing.allocator, ws_arrangement.Clip.initAudio(0, 32, .{
        .source_id = id,
        .source_start_frame = 0,
        .source_length_frames = 2,
    }));
    session.setSongMode(false);
    try testing.expect(session.engine.trackAt(0).audio_lane.?.regions[0].loop);

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    try testing.expect(!loaded.song_mode);
    const lane = loaded.engine.trackAt(0).audio_lane orelse return error.MissingRenderedLoop;
    try testing.expect(lane.regions[0].loop);
    try testing.expectEqual(2, lane.regions[0].end_frame);
}

test "freeze bundles keep the same cached audio offsets as project files" {
    const testing = std.testing;
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const id = try session.project.addAudioSource("one", 48_000, 1, &.{ 0.125, -0.25 });
    try session.arrangement.lane(0).?.place(testing.allocator, ws_arrangement.Clip.initAudio(0, 32, .{
        .source_id = id,
        .source_start_frame = 0,
        .source_length_frames = 2,
    }));
    const bytes = try saveBytes(testing.allocator, &session);
    defer testing.allocator.free(bytes);
    var restored = try loadBytes(testing.allocator, testing.io, bytes);
    defer restored.deinit();
    try testing.expectApproxEqAbs(@as(f32, -0.25), restored.project.audioSource(id).?.samples[1], wav_eps);

    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const path = try project_path.get();
    try save(testing.allocator, &session, testing.io, path);
    const disk = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(bytes.len + 1));
    defer testing.allocator.free(disk);
    try testing.expectEqualSlices(u8, bytes, disk);
}

test "save/load round-trip persists audio sources and regions" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const source_id = try session.project.addAudioSource("recorded", 48_000, 2, &.{ 0.25, -0.25, -0.125, 0.125 });
    try session.arrangement.lane(0).?.place(testing.allocator, ws_arrangement.Clip.initAudio(0, 32, .{
        .source_id = source_id,
        .source_start_frame = 0,
        .source_length_frames = 2,
        .gain_db = -3.0,
        .fade_in_frames = 1,
        .fade_out_frames = 2,
    }));
    try testing.expect(session.arrangement.lane(0).?.clips.items[0].addAudioTake(.{
        .source_id = source_id,
        .source_start_frame = 1,
        .source_length_frames = 1,
        .length_ticks = 16,
    }));
    session.setSongMode(true);
    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 1), loaded.project.audio_sources.items.len);
    try testing.expectEqual(@as(u16, 2), loaded.project.audio_sources.items[0].channel_count);
    try testing.expectApproxEqAbs(@as(f32, 0.25), loaded.project.audio_sources.items[0].samples[0], wav_eps);
    try testing.expectApproxEqAbs(@as(f32, -0.25), loaded.project.audio_sources.items[0].samples[1], wav_eps);
    const region = loaded.arrangement.lane(0).?.clips.items[0].content.audio;
    try testing.expectEqual(source_id, region.source_id);
    try testing.expectEqual(@as(u64, 1), region.source_length_frames);
    try testing.expectApproxEqAbs(@as(f32, -3.0), region.gain_db, 1e-6);
    try testing.expectEqual(@as(u64, 1), region.fade_in_frames);
    try testing.expectEqual(@as(u64, 2), region.fade_out_frames);
    try testing.expectEqual(@as(usize, 2), region.takeCount());
    try testing.expectEqual(@as(u64, 0), region.alternate_takes[0].?.source_start_frame);
    try testing.expectEqual(@as(u64, 2), region.alternate_takes[0].?.source_length_frames);
}

test "save/load preserves each embedded FLAC encoding until its audio changes" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var session = try Session.initDefault(allocator);
    defer session.deinit();
    const clip = [_]f32{ 0.25, -0.25, 0.5, -0.5 };
    try session.setInstrument(0, .slicer);
    session.racks.items[0].instrument.slicer.setSamples(try allocator.dupe(f32, &clip), "chop");
    try session.setInstrument(try session.addTrack("clip"), .sampler);
    const sampler = &session.racks.items[1].instrument.sampler;
    sampler.setSamples(try allocator.dupe(f32, &clip), "clip");
    sampler.pad.user_sample = true;
    try session.setInstrument(try session.addTrack("kit"), .drum_machine);
    const dm = &session.racks.items[2].instrument.drum_machine;
    dm.setPadSamples(3, try allocator.dupe(f32, &clip), "hit");
    dm.pads[3].?.pad.user_sample = true;
    try session.setInstrument(try session.addTrack("synth"), .poly_synth);
    const table = try wav.encodeFlacAlloc(aa, &clip, session.project.sample_rate, 1) orelse return error.TestUnexpectedResult;
    try session.racks.items[3].instrument.poly_synth.loadWavetable(.b, table);
    const id = try session.project.addAudioSource("take", 44_100, 2, &clip);
    try session.arrangement.lane(0).?.place(allocator, ws_arrangement.Clip.initAudio(0, 32, .{
        .source_id = id,
        .source_start_frame = 0,
        .source_length_frames = 2,
    }));

    // Zero means unknown for both frame sizes in FLAC STREAMINFO (RFC 9639
    // section 8.2). This makes a different valid encoding of the same PCM
    // even on a machine whose encoder happens to match the original.
    const original = try saveBytes(aa, &session);
    const offset: usize = @intCast(try persist_load.bundleSnapOffset(original));
    const snap = try persist_load.decodeSnapshot(aa, original[offset..], null);
    try testing.expectEqual(5, snap.audio_cache.len);
    for (snap.audio_cache) |entry| {
        const blob = original[@intCast(entry.offset)..][0..@intCast(entry.len)];
        try testing.expectEqualStrings("fLaC", blob[0..4]);
        @memset(blob[12..18], 0);
    }

    const input = try aa.dupe(u8, original);
    var loaded = try loadBytes(allocator, testing.io, input);
    defer loaded.deinit();
    @memset(input, 0); // No owner may borrow from the file buffer.
    try testing.expectEqualSlices(u8, original, try saveBytes(aa, &loaded));

    const slicer = &loaded.racks.items[0].instrument.slicer;
    slicer.setSamples(try allocator.dupe(f32, &.{0.75}), "new");
    var edited = try loadBytes(allocator, testing.io, try saveBytes(aa, &loaded));
    defer edited.deinit();
    const samples = edited.racks.items[0].instrument.slicer.samples;
    try testing.expectEqual(1, samples.len);
    try testing.expectApproxEqAbs(@as(f32, 0.75), samples[0], wav_eps);
}

test "loading a converted slicer clip does not cache the input as mono project audio" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .slicer);
    const clip = [_]f32{ 0.25, 0.5 } ** 256;
    const sr = session.project.sample_rate;
    const key = "t0clip.flac";
    const snap: Snapshot = .{
        .tracks = &.{.{ .name = "clip" }},
        .racks = &.{.{ .content = .{ .slicer = .{ .sample_file = key } } }},
    };
    for ([_]u32{ sr, sr / 2 }, [_]u16{ 2, 1 }) |rate, channels| {
        const data = try wav.encodeFlacAlloc(aa, &clip, rate, channels) orelse return error.TestUnexpectedResult;
        const header = [_]u8{0} ** persist_types.bundle_header_len;
        const file = try std.mem.concat(aa, u8, &.{ &header, data });
        persist_load.restoreSamples(testing.io, .{
            .file = file,
            .snap_offset = file.len,
            .entries = &.{.{ .name = key, .offset = header.len, .len = data.len }},
        }, &snap, &session);
        const sl = &session.racks.items[0].instrument.slicer;
        try testing.expectEqual(clip.len * sr / rate / channels, sl.samples.len);
        try testing.expect(sl.cached_flac == null);
    }
}

test "saving an audio source twice encodes it once and reuses the cache" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    var samples: [4800]f32 = undefined;
    for (&samples, 0..) |*s, i| s.* = 0.4 * @sin(@as(f32, @floatFromInt(i)) * 0.1);
    const source_id = try session.project.addAudioSource("recorded", 48_000, 1, &samples);
    try session.arrangement.lane(0).?.place(testing.allocator, ws_arrangement.Clip.initAudio(0, 32, .{
        .source_id = source_id,
        .source_start_frame = 0,
        .source_length_frames = samples.len,
    }));

    try testing.expectEqual(@as(?[]const u8, null), session.project.audio_sources.items[0].cached_flac);
    try save(testing.allocator, &session, testing.io, wsj_path);
    const first_encode = session.project.audio_sources.items[0].cached_flac orelse return error.TestUnexpectedResult;

    // A second save with nothing changed must reuse the same bytes, not
    // encode fresh ones - proven by pointer identity, not just equal
    // content, since a fresh encode of identical audio would also compare
    // equal by value.
    try save(testing.allocator, &session, testing.io, wsj_path);
    const second_encode = session.project.audio_sources.items[0].cached_flac orelse return error.TestUnexpectedResult;
    try testing.expectEqual(first_encode.ptr, second_encode.ptr);
    try testing.expectEqual(first_encode.len, second_encode.len);

    // What actually landed in the file still decodes to the source audio -
    // the cache isn't just present, it's what got written both times.
    var loaded = try load(testing.allocator, testing.io, wsj_path);
    defer loaded.deinit();
    try testing.expectEqual(samples.len, loaded.project.audio_sources.items[0].samples.len);
    for (samples, loaded.project.audio_sources.items[0].samples) |a, b| try testing.expectApproxEqAbs(a, b, wav_eps);
}

test "saving a drum pad twice encodes it once and reuses the cache" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("padcache.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .drum_machine);
    const dm = &session.racks.items[0].instrument.drum_machine;

    var clip_data: [4800]f32 = undefined;
    for (&clip_data, 0..) |*s, i| s.* = 0.4 * @sin(@as(f32, @floatFromInt(i)) * 0.1);
    const clip = try testing.allocator.dupe(f32, &clip_data);
    dm.setPadSamples(3, clip, "usr");
    dm.pads[3].?.pad.user_sample = true;

    try testing.expectEqual(@as(?[]const u8, null), dm.pads[3].?.pad.cached_flac);
    try save(testing.allocator, &session, testing.io, wsj_path);
    const first_encode = dm.pads[3].?.pad.cached_flac orelse return error.TestUnexpectedResult;

    // A second save with nothing changed must reuse the same bytes, not
    // encode fresh ones - proven by pointer identity, same as the
    // AudioSource cache test above.
    try save(testing.allocator, &session, testing.io, wsj_path);
    const second_encode = dm.pads[3].?.pad.cached_flac orelse return error.TestUnexpectedResult;
    try testing.expectEqual(first_encode.ptr, second_encode.ptr);

    // Loading a new sample onto the pad invalidates the stale encode rather
    // than reusing it for different audio.
    const clip2 = try testing.allocator.dupe(f32, &[_]f32{ 0.1, -0.1 });
    dm.setPadSamples(3, clip2, "usr2");
    dm.pads[3].?.pad.user_sample = true;
    try testing.expectEqual(@as(?[]const u8, null), dm.pads[3].?.pad.cached_flac);
}

test "saving drops audio sources no clip plays any more" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    // What `:consolidate` leaves behind: the baked source is played, the one
    // it was rendered from is not.
    const played = try session.project.addAudioSource("kept", 48_000, 1, &.{ 0.25, -0.25 });
    const orphan = try session.project.addAudioSource("superseded", 48_000, 1, &.{ 0.5, -0.5 });
    try session.arrangement.lane(0).?.place(testing.allocator, ws_arrangement.Clip.initAudio(0, 32, .{
        .source_id = played,
        .source_start_frame = 0,
        .source_length_frames = 2,
    }));
    try save(testing.allocator, &session, testing.io, wsj_path);
    // The live project still has both, so undo can still reach the orphan.
    try testing.expectEqual(@as(usize, 2), session.project.audio_sources.items.len);

    var loaded = try load(testing.allocator, testing.io, wsj_path);
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 1), loaded.project.audio_sources.items.len);
    try testing.expectEqual(played, loaded.project.audio_sources.items[0].id);
    try testing.expect(loaded.project.audioSource(orphan) == null);
}

test "save/load round-trip persists a :load-imported wavetable, default state caches no audio" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    const s = &session.racks.items[0].instrument.poly_synth;

    // A synth that never touches wavetables shouldn't cache any audio.
    try save(testing.allocator, &session, testing.io, wsj_path);
    try testing.expectEqual(@as(u64, 0), try testCacheBytes(wsj_path));

    // Emulate :load on OSC B.
    var samples: [wavetable_mod.frame_len * 2]f32 = undefined;
    @memset(samples[0..wavetable_mod.frame_len], -1.0);
    @memset(samples[wavetable_mod.frame_len..], 1.0);
    var wav_buf: [wavetable_mod.frame_len * 2 * 4 + 64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&wav_buf);
    try wav.write(&writer, session.project.sample_rate, 1, &samples, .pcm16);
    try s.loadWavetable(.b, writer.buffered());
    s.osc_b_wt_pos = 0.5;

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    const ls = &loaded.racks.items[0].instrument.poly_synth;
    try testing.expectEqual(@as(usize, 2), ls.osc_b_wt.frame_count);
    // Wider tolerance than a single WAV round trip's `wav_eps`: this value
    // passes through pcm16 three times (this test's own synthetic WAV, the
    // cache export, then the cache reload), compounding quantization.
    try testing.expectApproxEqAbs(@as(f32, -1.0), ls.osc_b_wt.frames[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 1.0), ls.osc_b_wt.frames[wavetable_mod.frame_len], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.5), ls.osc_b_wt_pos, 1e-4);
    // OSC A never got a `:load` call - still the bundled default,
    // nothing cached for it.
    try testing.expect(!ls.wt_user);
}

test "save/load round-trip persists a loaded soundfont, its cached .sf2, and the selected preset" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .soundfont);
    const sf = &session.racks.items[0].instrument.soundfont;

    const sf2_bytes = try soundfont_mod.buildTestSf2(testing.allocator, true, session.project.sample_rate);
    defer testing.allocator.free(sf2_bytes);
    try sf.loadSf2(sf2_bytes);
    sf.gain = 0.6;
    sf.pan = 0.4;
    sf.transpose_semitones = -5.0;

    try save(testing.allocator, &session, testing.io, wsj_path);
    // The .sf2 goes into the cache byte for byte, not re-encoded.
    const project_bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, wsj_path, testing.allocator, .limited(64 * 1024 * 1024));
    defer testing.allocator.free(project_bytes);
    try testing.expect(std.mem.indexOf(u8, project_bytes, sf2_bytes) != null);

    var loaded = try load(testing.allocator, testing.io, wsj_path);
    defer loaded.deinit();
    const ls = &loaded.racks.items[0].instrument.soundfont;
    try testing.expectEqual(@as(usize, 1), ls.presetCount());
    try testing.expectEqualStrings("Test Preset", ls.presetName());
    try testing.expectApproxEqAbs(@as(f32, 0.6), ls.gain, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.4), ls.pan, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -5.0), ls.transpose_semitones, 1e-6);
}

test "save/load round-trip persists bundled acoustic id without cached audio" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.get();

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .acoustic);
    try session.racks.items[0].instrument.acoustic.loadBuiltin(testing.io, .harpsichord);
    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    // The kind survives too, not just the bank - acoustic and soundfont are
    // separate instruments that happen to share a snapshot shape.
    const sf = &loaded.racks.items[0].instrument.acoustic;
    try testing.expectEqual(@import("dsp/builtin_library.zig").Id.harpsichord, sf.builtin.?);
    try testing.expectEqualStrings("Italian Harpsichord", sf.presetName());
}

test "buildSession: A/B loop region lands in project and transport" {
    const testing = std.testing;
    const snap: Snapshot = .{
        .loop_enabled = true,
        .loop_start_bar = 2,
        .loop_end_bar = 4,
        .tracks = &.{.{ .name = "t" }},
        .racks = &.{.{ .label = "t", .content = .empty }},
    };
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();
    try testing.expect(session.project.loop_enabled);
    try testing.expectEqual(@as(u32, 2), session.project.loop_start_bar);
    // 120 bpm 4/4 @ 48k → 96_000 frames per bar.
    try testing.expect(session.engine.transport.loop_enabled);
    try testing.expectEqual(@as(u64, 192_000), session.engine.transport.loop_start_frames);
    try testing.expectEqual(@as(u64, 384_000), session.engine.transport.loop_end_frames);

    // An inverted region deserialises disabled.
    var bad = try buildSession(testing.allocator, &.{
        .loop_enabled = true,
        .loop_start_bar = 4,
        .loop_end_bar = 2,
        .tracks = &.{.{ .name = "t" }},
        .racks = &.{.{ .label = "t", .content = .empty }},
    });
    defer bad.deinit();
    try testing.expect(!bad.engine.transport.loop_enabled);
}

test "save/load round-trip persists LFO 2/3, macros, and their matrix sources" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("lfo23.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    session.racks.items[0].instrument = .{ .poly_synth = try PolySynth.init(testing.allocator, session.project.sample_rate) };
    const s = &session.racks.items[0].instrument.poly_synth;
    // zig fmt: off
    s.lfo2_shape = .sh;  s.lfo2_rate_hz = 6.5;
    s.lfo3_shape = .chaos; s.lfo3_rate_hz = 0.25;
    s.macro1 = 0.33; s.macro4 = 0.9;
    s.macro_labels[0].set("brightness"); s.macro_labels[3].set("grit");
    s.mod_matrix[0] = .{ .source = .lfo2, .dest = 21,                 .depth = 0.5 };
    s.mod_matrix[1] = .{ .source = .mac1, .dest = PolySynth.dest_amp, .depth = -0.3 };
    // zig fmt: on

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const ls = &loaded.racks.items[0].instrument.poly_synth;
    try testing.expectEqual(synth_mod.LfoShape.sh, ls.lfo2_shape);
    try testing.expectApproxEqAbs(@as(f32, 6.5), ls.lfo2_rate_hz, 1e-6);
    try testing.expectEqual(synth_mod.LfoShape.chaos, ls.lfo3_shape);
    try testing.expectApproxEqAbs(@as(f32, 0.25), ls.lfo3_rate_hz, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.33), ls.macro1, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.9), ls.macro4, 1e-6);
    try testing.expectEqualStrings("brightness", ls.macroLabel(0).?);
    try testing.expectEqualStrings("grit", ls.macroLabel(3).?);
    try testing.expect(ls.macroLabel(1) == null);
    try testing.expectEqual(synth_mod.ModSource.lfo2, ls.mod_matrix[0].source);
    try testing.expectEqual(synth_mod.ModSource.mac1, ls.mod_matrix[1].source);
    try testing.expectApproxEqAbs(@as(f32, -0.3), ls.mod_matrix[1].depth, 1e-6);
}

test "save/load round-trip persists a drawn LFO shape's points" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("lfo_custom.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    session.racks.items[0].instrument = .{ .poly_synth = try PolySynth.init(testing.allocator, session.project.sample_rate) };
    const s = &session.racks.items[0].instrument.poly_synth;
    s.lfo_shape = .drawn;
    s.lfo_custom[0][0] = .{ .phase = 0.0, .value = -0.6 };
    s.lfo_custom[0][1] = .{ .phase = 0.4, .value = 0.8 };
    s.lfo_custom[0][2] = .{ .phase = 1.0, .value = -0.6 };
    s.lfo_custom_count[0] = 3;
    s.lfo3_shape = .drawn;
    s.lfo_custom[2][0] = .{ .phase = 0.0, .value = 1.0 };
    s.lfo_custom[2][1] = .{ .phase = 1.0, .value = -1.0 };
    s.lfo_custom_count[2] = 2;

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const ls = &loaded.racks.items[0].instrument.poly_synth;
    try testing.expectEqual(synth_mod.LfoShape.drawn, ls.lfo_shape);
    try testing.expectEqual(@as(u8, 3), ls.lfo_custom_count[0]);
    try testing.expectApproxEqAbs(@as(f32, 0.4), ls.lfo_custom[0][1].phase, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.8), ls.lfo_custom[0][1].value, 1e-6);
    try testing.expectEqual(synth_mod.LfoShape.drawn, ls.lfo3_shape);
    try testing.expectEqual(@as(u8, 2), ls.lfo_custom_count[2]);
    try testing.expectApproxEqAbs(@as(f32, -1.0), ls.lfo_custom[2][1].value, 1e-6);
    // LFO 2 round-trips its untouched default sine, bends and all.
    try testing.expectEqual(synth_mod.LfoWave.sine, synth_mod.lfoWaveOf(ls.lfo_custom[1][0..ls.lfo_custom_count[1]]));
}

test "a synth preset replaces the whole FX chain and rebinds its mod rows" {
    const testing = std.testing;
    var rack = Rack{
        .instrument = .{ .poly_synth = try PolySynth.init(testing.allocator, 48_000) },
        .label = "test",
    };
    defer rack.deinit(testing.allocator);
    _ = try rack.fx.insert(testing.allocator, 0, .comp, 48_000);

    var first: PolySynth.Patch = .{};
    first.fx_chorus_on = true;
    first.fx_reverb_on = true;
    first.fx_dist_on = true;
    first.mod_matrix[0] = .{ .source = .mac1, .dest = 85, .depth = 0.5 };
    {
        var old = try applySynthPatch(testing.allocator, &rack, first, 48_000);
        old.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 3), rack.fx.units.items.len);
    const sat = rack.fx.find(.sat).?;
    try testing.expectEqual(sat.instance_id, rack.instrument.poly_synth.mod_matrix[0].fx_instance_id);

    var second: PolySynth.Patch = .{};
    second.fx_delay_on = true;
    {
        var old = try applySynthPatch(testing.allocator, &rack, second, 48_000);
        old.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 1), rack.fx.units.items.len);
    try testing.expectEqual(rack_mod.FxKind.delay, rack.fx.units.items[0].kind());

    // The same path a `:synth-preset` runs, against a shipped preset that
    // modulates an FX param (warm-pad's mac3 -> reverb mix). A row left on
    // instance 0 modulates nothing, which is exactly how this broke once.
    const warm = for (@import("dsp/synth_presets.zig").presets) |p| {
        if (std.mem.eql(u8, p.name, "warm-pad")) break p;
    } else return error.PresetMissing;
    {
        var old = try applySynthPreset(testing.allocator, &rack, warm, 48_000);
        old.deinit(testing.allocator);
    }
    const reverb = rack.fx.find(.reverb).?;
    // Both halves of the binding have to survive onto the live synth. The
    // row must name the unit AND the unit's own param index (2, reverb mix)
    // rather than the legacy synth id it was authored as (115), because the
    // index is what the unit asks the mod bus for. Asserting only the
    // instance is how this stayed broken: every factory preset published its
    // FX routes under an id nothing queried.
    const row = for (rack.instrument.poly_synth.mod_matrix) |r| {
        if (r.fx_instance_id == reverb.instance_id) break r;
    } else return error.PresetRowMissing;
    try testing.expectEqual(@as(u16, 2), row.dest);

    // And the route resolves end to end: macro 3 up, reverb mix modulated.
    var chain_buf: [rack_mod.Rack.chain_cap]@import("dsp/device.zig").Device = undefined;
    _ = rack.chain(&chain_buf); // hands the units the synth's mod bus
    const synth = &rack.instrument.poly_synth;
    synth.macro3 = 1.0;
    synth.noteOn(60, 1.0);
    var audio: [512]f32 = undefined;
    for (0..8) |_| {
        @memset(&audio, 0);
        synth.processBlock(&audio);
    }
    try testing.expectApproxEqAbs(@as(f32, 0.4), synth.fx_mod_bus.amount(reverb.instance_id, 2), 0.005); // macro smoothing
}

test "a preset builds inserts its patch fields cannot describe, and binds rows to them" {
    const testing = std.testing;
    const presets_mod = @import("dsp/synth_presets.zig");
    var rack = Rack{
        .instrument = .{ .poly_synth = try PolySynth.init(testing.allocator, 48_000) },
        .label = "test",
    };
    defer rack.deinit(testing.allocator);

    // utility is one of the ten kinds fx_order cannot name. Param 11 is its
    // mono-below crossover; the row targets param 0 (gain) on the first spec,
    // written as instance 1 because the real id does not exist until build.
    var patch: PolySynth.Patch = .{};
    patch.fx_reverb_on = true; // a legacy unit too, to prove the two coexist
    patch.mod_matrix[0] = .{ .source = .mac1, .dest = 0, .depth = 0.5, .fx_instance_id = 1 };
    const preset: presets_mod.Preset = .{
        .name = "generic",
        .category = "bass",
        .tags = &.{"wstudio"},
        .patch = patch,
        .fx = &.{
            .{ .kind = .utility, .params = &.{.{ .idx = 11, .value = 120.0 }} },
        },
    };
    {
        var old = try applySynthPreset(testing.allocator, &rack, preset, 48_000);
        old.deinit(testing.allocator);
    }

    // Both units exist, and the generic one lands after the legacy one.
    try testing.expectEqual(@as(usize, 2), rack.fx.units.items.len);
    try testing.expectEqual(rack_mod.FxKind.reverb, rack.fx.units.items[0].kind());
    const utility = rack.fx.find(.utility).?;
    try testing.expectApproxEqAbs(@as(f32, 120.0), utility.payload.utility.mono_below_hz, 1e-6);

    // The placeholder became the real instance id, so the row modulates it.
    try testing.expectEqual(utility.instance_id, rack.instrument.poly_synth.mod_matrix[0].fx_instance_id);
    try testing.expect(utility.instance_id != 1);
}

test "save/load round-trip persists an EQ band's lowpass/highpass type and slope" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("eq_type.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const unit = try session.racks.items[0].fx.insert(testing.allocator, 0, .eq, session.project.sample_rate);
    unit.payload.eq.setType(0, .highpass, 3);
    unit.payload.eq.setType(1, .lowpass, 2);

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    const eq = &loaded.racks.items[0].fx.units.items[0].payload.eq;
    try testing.expectEqual(eq_mod.BandKind.highpass, eq.bands[0].kind);
    try testing.expectEqual(@as(u8, 3), eq.bands[0].slope);
    try testing.expectEqual(eq_mod.BandKind.lowpass, eq.bands[1].kind);
    try testing.expectEqual(@as(u8, 2), eq.bands[1].slope);
    // Untouched bands keep the default peak type.
    try testing.expectEqual(eq_mod.BandKind.peak, eq.bands[2].kind);
}

test "save/load round-trip persists enabled/solo/stereo-mode/dynamic-EQ/auto-gain" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("eq_dyn.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const unit = try session.racks.items[0].fx.insert(testing.allocator, 0, .eq, session.project.sample_rate);
    var e = &unit.payload.eq;
    e.setType(0, .tiltshelf, 1);
    e.setType(1, .notch, 2);
    e.setEnabled(0, false);
    e.setSolo(2, true);
    e.setStereoMode(3, .mid);
    e.setDynEnabled(4, true);
    e.setDynThreshold(4, -18.0);
    e.setDynAmount(4, 7.5);
    e.setAutoGain(true);

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    e = &loaded.racks.items[0].fx.units.items[0].payload.eq;
    try testing.expect(!e.bands[0].enabled);
    try testing.expectEqual(eq_mod.BandKind.tiltshelf, e.bands[0].kind);
    try testing.expectEqual(eq_mod.BandKind.notch, e.bands[1].kind);
    try testing.expectEqual(@as(u8, 2), e.bands[1].slope);
    try testing.expect(e.bands[2].solo);
    try testing.expectEqual(eq_mod.StereoMode.mid, e.bands[3].stereo_mode);
    try testing.expect(e.bands[4].dyn_enabled);
    try testing.expectApproxEqAbs(@as(f32, -18.0), e.bands[4].dyn_threshold_db, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 7.5), e.bands[4].dyn_amount_db, 1e-4);
    try testing.expect(e.auto_gain);
}

/// Render `blocks` blocks from `session` starting at frame 0 into `out`.
fn renderFromStart(session: *Session, out: []f32, block_frames: usize) void {
    session.engine.transport.seekFrames(0);
    session.engine.transport.play();
    var i: usize = 0;
    while (i + block_frames <= out.len) : (i += block_frames) {
        session.engine.process(out[i..][0..block_frames]);
    }
}

// The property every per-field round-trip test only approximates: a project
// read back off disk has to *sound* like the session that wrote it. Field
// assertions can only check what someone thought to assert, and they say
// nothing about the derived, engine-side state a load has to rebuild -
// chains, sidechain routing, group buses, the song buffers. Rendering both
// and comparing samples covers all of it at once, and it is what actually
// matters about a save file.
//
// Kept cheap on purpose: a handful of shapes, 32 blocks each.
test "a loaded project renders sample-identical to the session that saved it" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("render.wsj");

    const Cases = struct {
        /// A synth pattern through a track FX chain, into a group bus with
        /// its own FX, into a master chain - every routing stage at once.
        fn full(s: *Session) !void {
            try s.setInstrument(0, .poly_synth);
            const pp = &s.racks.items[0].pattern_player.?;
            pp.length_beats = 4.0;
            pp.addNote(.{ .pitch = 60, .start_beat = 0.0, .duration_beat = 1.0 });
            pp.addNote(.{
                .pitch = 67,
                .start_beat = 1.5,
                .duration_beat = 0.5,
                .velocity = 0.5,
                // Per-note expression rides the same round trip as velocity:
                // a note that saves centred and in tune has lost it.
                .art = .{ .pan = -0.6, .fine_cents = 25.0, .release_scale = 2.5 },
            });
            _ = try s.racks.items[0].fx.insert(s.allocator, 0, .delay, s.project.sample_rate);
            s.syncTrackChain(0, s.racks.items[0]);
            // Both writes App.setTrackGain/setTrackPan make - the struct the
            // file is built from, and the engine that renders.
            s.project.tracks.items[0].gain_db = -3.0;
            s.project.tracks.items[0].pan = -0.4;
            _ = s.engine.send(.{ .set_track_gain = .{ .track = 0, .gain = types.dbToGain(-3.0) } });
            _ = s.engine.send(.{ .set_track_pan = .{ .track = 0, .pan = -0.4 } });
            const g = try s.addGroup("bus");
            s.assignTrackGroup(0, g);
            s.setGroupGain(g, -4.5);
            _ = try s.groups[g].?.fx.insert(s.allocator, 0, .reverb, s.project.sample_rate);
            s.syncGroupChain(g);
            _ = try s.master_fx.insert(s.allocator, 0, .comp, s.project.sample_rate);
            s.syncMasterChain();
            s.project.tempo_bpm = 137.5;
        }

        /// A drum kit's pads and steps, which load regenerates rather than
        /// reads back (see `DrumSnap.kit`).
        fn drums(s: *Session) !void {
            try s.setInstrument(0, .drum_machine);
            const dm = &s.racks.items[0].instrument.drum_machine;
            try dm.loadKitVariant(drum_kit.byName("digital").?);
            dm.toggleStep(0, 0);
            dm.toggleStep(1, 4);
            dm.setStepVel(1, 4, 77);
        }

        /// Song mode: the device song buffers are rebuilt from placed clips
        /// on load, not stored.
        fn song(s: *Session) !void {
            try s.setInstrument(0, .poly_synth);
            const pp = &s.racks.items[0].pattern_player.?;
            pp.length_beats = 4.0;
            pp.addNote(.{ .pitch = 60, .start_beat = 0.0, .duration_beat = 1.0 });
            try s.stampClipAtTick(0, 0);
            try s.stampClipAtTick(0, time_grid.barTicks(4, 4) * 2);
            s.setSongMode(true);
        }
    };

    const block_frames = 256;
    const total = 32 * block_frames;
    const live = try testing.allocator.alloc(f32, total);
    defer testing.allocator.free(live);
    const reloaded = try testing.allocator.alloc(f32, total);
    defer testing.allocator.free(reloaded);

    inline for (.{ Cases.full, Cases.drums, Cases.song }) |build| {
        var s = try Session.initDefault(testing.allocator);
        defer s.deinit();
        try build(&s);
        try save(testing.allocator, &s, testing.io, wsj_path);
        var l = try load(testing.allocator, testing.io, wsj_path);
        defer l.deinit();

        renderFromStart(&s, live, block_frames);
        renderFromStart(&l, reloaded, block_frames);

        var peak: f32 = 0;
        for (live) |v| peak = @max(peak, @abs(v));
        // A silent render would pass the comparison for the wrong reason.
        try testing.expect(peak > 1e-4);
        for (live, reloaded) |a, b| try testing.expectApproxEqAbs(a, b, 1e-6);
    }
}

test "save/load keeps both sides of a vertical pitch bend" {
    const testing = std.testing;
    var path = TestProjectPath.init();
    defer path.deinit();
    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    const pp = &session.racks.items[0].pattern_player.?;
    pp.addNote(.{ .pitch = 60, .start_beat = 0, .duration_beat = 2 });
    const curve = &pp.notes[0].pitch_bend;
    try testing.expect(curve.setPoint(0, 0));
    try testing.expect(curve.setPoint(0.5, 2));
    try testing.expect(curve.setPoint(1, 9));
    try testing.expect(curve.movePoint(1, 1, 2));
    try testing.expectEqual(1, curve.valueAt(0.5));
    try session.stampClip(0, 0);

    var loaded = try testRoundTrip(&session, try path.get());
    defer loaded.deinit();
    const restored = loaded.racks.items[0].pattern_player.?.notes[0].pitch_bend;
    try testing.expectEqual(1, restored.valueAt(0.5));
    try testing.expectEqualDeep(curve.*, restored);
    try testing.expectEqualDeep(curve.*, loaded.arrangement.lane(0).?.clips.items[0].content.melodic.notes[0].pitch_bend);
}

test "save/load preserves per-note pitch bend breakpoints" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("bend.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    var bend: pattern_mod.PitchBendCurve = .{};
    _ = bend.setPoint(0.25, -1.0);
    _ = bend.setPoint(0.75, 1.5);
    session.racks.items[0].pattern_player.?.addNote(.{ .pitch = 60, .start_beat = 0, .duration_beat = 2, .pitch_bend = bend });
    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    const restored = loaded.racks.items[0].pattern_player.?.notes[0].pitch_bend;
    try testing.expectEqual(@as(u8, 2), restored.count);
    try testing.expectEqual(@as(f32, 0.25), restored.points[0].position);
    try testing.expectEqual(@as(f32, -1.0), restored.points[0].semitones);
    try testing.expectEqual(@as(f32, 0.75), restored.points[1].position);
    try testing.expectEqual(@as(f32, 1.5), restored.points[1].semitones);
}

/// Write a .wsj holding `snap` and no audio at all, the way `save` would.
/// Lets a test hand `load` a file it could never produce itself.
fn writeSnapshotFile(path: []const u8, snap: Snapshot) !void {
    const testing = std.testing;
    var buf: std.Io.Writer.Allocating = try .initCapacity(testing.allocator, 64);
    defer buf.deinit();
    var header: [persist_types.bundle_header_len]u8 = @splat(0);
    header[0..persist_types.bundle_magic.len].* = persist_types.bundle_magic;
    std.mem.writeInt(u64, header[persist_types.bundle_magic.len..][0..8], persist_types.bundle_header_len, .little);
    try buf.writer.writeAll(&header);
    try persist_bin.encodeCompressed(testing.allocator, &buf.writer, snap);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = buf.written() });
}

test "format version before compression still reports the matching build" {
    const testing = std.testing;
    var details: LoadDetails = .{};
    try testing.expectError(error.UnsupportedVersion, persist_load.decodeSnapshot(testing.allocator, "{\n  \"version\": 58,\n  \"tempo_bpm\": 120\n}", &details));
    try testing.expectEqual(58, details.version);
    try testing.expectError(error.UnsupportedVersion, persist_load.decodeSnapshot(testing.allocator, &.{ 59, 0, 0, 0, 0, 0, 0, 94, 64 }, &details));
    try testing.expectEqual(59, details.version);
}

test "format version is checked before decoding a different snapshot layout" {
    const testing = std.testing;
    for ([_]u32{ file_version - 1, file_version + 1, 200 }) |version| {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        try buf.writer.writeAll(&persist_types.bundle_magic);
        try buf.writer.writeInt(u64, persist_types.bundle_header_len, .little);
        // A valid zlib stream with only the version in common with Snapshot.
        try persist_bin.encodeCompressed(testing.allocator, &buf.writer, .{ version, @as(u8, 255) });
        try testing.expectError(error.UnsupportedVersion, loadBytes(testing.allocator, testing.io, buf.written()));
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var details: LoadDetails = .{};
        try testing.expectError(error.UnsupportedVersion, convert.toJsonWithDetails(testing.allocator, buf.written(), &out.writer, &details));
        try testing.expectEqual(version, details.version);
        try testing.expectEqual(0, out.written().len);
    }
}

test "plugin snapshot errors identify missing instruments and effects before the project path" {
    const testing = std.testing;
    const sandbox = &@import("plugin_host/bridge.zig").sandbox_enabled;
    const saved = sandbox.swap(false, .acq_rel);
    defer sandbox.store(saved, .release);
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const path = try project_path.getNamed("long-project-name.wsj");

    for ([_]Snapshot{
        .{
            .tracks = &.{.{ .name = "synth" }},
            .racks = &.{.{ .label = "synth", .content = .{ .clap = .{ .path = "absent/Synth.clap", .plugin_id = "missing" } } }},
        },
        .{
            .tracks = &.{.{ .name = "track" }},
            .racks = &.{.{ .label = "track", .content = .empty }},
            .master_fx_chain = &.{.{ .content = .{ .vst3 = .{ .path = "absent/Delay.vst3", .class_id = "0" ** 32 } } }},
        },
    }, [_][]const u8{ "Synth.clap", "Delay.vst3" }) |snap, name| {
        try writeSnapshotFile(path, snap);
        var details: LoadDetails = .{};
        if (loadWithDetails(testing.allocator, testing.io, path, &details)) |session| {
            var loaded = session;
            loaded.deinit();
            return error.ExpectedMissingPlugin;
        } else |err| {
            var buf: [80]u8 = undefined;
            const msg = @import("project_load_error.zig").message(&buf, path, err, &details);
            try testing.expect(std.mem.indexOf(u8, msg, "missing") != null);
            try testing.expect(std.mem.indexOf(u8, msg, name) != null);
            try testing.expect(std.mem.indexOf(u8, msg, "settings") != null);
        }
    }
}

test "legacy JSON project files are protected from export and report the version mismatch" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const path = try project_path.getNamed("old.wsj");

    for ([_][]const u8{ "26", "27" }) |version| {
        var buf: [128]u8 = undefined;
        const header = try std.fmt.bufPrint(&buf, "{{\n  \"version\": {s},\n  \"tempo_bpm\": 120,\n  \"beats_per_bar\": 4\n}}", .{version});
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = header });
        try testing.expect(try isProjectFile(testing.io, path));
        try testing.expectError(error.UnsupportedVersion, load(testing.allocator, testing.io, path));
    }

    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "{\n  \"version\": 1,\n  \"name\": \"other\"\n}" });
    try testing.expect(!try isProjectFile(testing.io, path));
    try testing.expectError(error.NotAProjectFile, load(testing.allocator, testing.io, path));
}

test "a file from another format version is refused, not half-read" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("old.wsj");

    var snap: Snapshot = .{
        .tracks = &.{.{ .name = "lead" }},
        .racks = &.{.{ .label = "lead", .content = .empty }},
    };
    snap.version = file_version + 1;
    try writeSnapshotFile(wsj_path, snap);

    var details: LoadDetails = .{};
    try testing.expectError(error.UnsupportedVersion, loadWithDetails(testing.allocator, testing.io, wsj_path, &details));
    try testing.expectEqual(snap.version, details.version);
}

test "buildSession: a zero meter denominator is refused and a stray tuning root falls back to C" {
    const testing = std.testing;
    const tracks = [_]TrackSnap{.{ .name = "A" }};
    const racks = [_]RackSnap{.{ .label = "Empty", .content = .empty }};
    var snap: Snapshot = .{ .tracks = &tracks, .racks = &racks, .meter_denominator = 0 };
    try testing.expectError(error.MalformedProject, buildSession(testing.allocator, &snap));

    snap.meter_denominator = 4;
    snap.meter_points = &.{.{ .beat = 0, .numerator = 4, .denominator = 0 }};
    try testing.expectError(error.MalformedProject, buildSession(testing.allocator, &snap));

    snap.meter_points = &.{};
    snap.tuning.root = 15;
    var session = try buildSession(testing.allocator, &snap);
    defer session.deinit();
    try testing.expectEqual(@as(u4, 0), session.project.tuning.root);
}

test "a truncated or bit-rotted project file is refused" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("cut.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    try save(testing.allocator, &session, testing.io, wsj_path);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, wsj_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = wsj_path, .data = bytes[0 .. bytes.len / 2] });
    try testing.expectError(error.CorruptProjectFile, load(testing.allocator, testing.io, wsj_path));

    // One flipped bit in the middle of the stream. Whether inflate itself
    // trips or the adler32 does, it never reaches a session.
    bytes[bytes.len / 2] ^= 0x40;
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = wsj_path, .data = bytes });
    try testing.expectError(error.CorruptProjectFile, load(testing.allocator, testing.io, wsj_path));
}

test "save/load round-trip persists a pitch shifter, and its heap buffers survive dupe" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("pitch.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const sr = session.project.sample_rate;
    const unit = try session.master_fx.insert(testing.allocator, 0, .pitch_shift, sr);
    unit.payload.pitch_shift.semitones = -7.0;
    unit.payload.pitch_shift.cents = 12.0;
    unit.payload.pitch_shift.formant = 5.0;
    unit.payload.pitch_shift.mix = 0.4;
    session.syncMasterChain();

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const p = &loaded.master_fx.units.items[0].payload.pitch_shift;
    try testing.expectApproxEqAbs(@as(f32, -7.0), p.semitones, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 12.0), p.cents, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 5.0), p.formant, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.4), p.mix, 1e-4);
    // Loaded from a file, so the buffers are freshly allocated, not aliased from
    // the saved session - the same rule chorus/delay/reverb follow.
    try testing.expect(p.pending[0].ptr != unit.payload.pitch_shift.pending[0].ptr);

    var copy = try loaded.master_fx.units.items[0].payload.dupe(testing.allocator, sr);
    defer copy.deinit(testing.allocator);
    try testing.expectApproxEqAbs(@as(f32, -7.0), copy.pitch_shift.semitones, 1e-4);
    try testing.expect(copy.pitch_shift.pending[0].ptr != p.pending[0].ptr);
}

test "save/load round-trip persists controllers and learned CCs, dropping targets on tracks that are gone" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("ctrl.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    _ = try session.addTrack("second");

    // Slot 2, not 0 - the saved index has to survive, not the array position.
    session.project.controllers[2] = .{ .shape = .triangle, .beats = 8.0, .depth = 0.75, .phase = 0.25 };
    session.project.controllers[2].?.targets[0] = .{
        .track = 1,
        .param_id = 21,
        .center = 1000.0,
        .lo = 20.0,
        .hi = 20_000.0,
    };
    // A target on a track this project doesn't have must not come back.
    session.project.controllers[2].?.targets[1] = .{
        .track = 40,
        .param_id = 3,
        .center = 0.5,
        .lo = 0.0,
        .hi = 1.0,
    };
    session.project.cc_bindings[0] = .{ .cc = 74, .target = .{
        .track = 1,
        .param_id = 21,
        .center = 1000.0,
        .lo = 20.0,
        .hi = 20_000.0,
    } };
    // ...and neither must a CC binding on one.
    session.project.cc_bindings[1] = .{ .cc = 75, .target = .{
        .track = 40,
        .param_id = 3,
        .center = 0.5,
        .lo = 0.0,
        .hi = 1.0,
    } };
    session.syncModulation();

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    try testing.expect(loaded.project.controllers[0] == null);
    const c = loaded.project.controllers[2].?;
    try testing.expectEqual(lfo_mod.Shape.triangle, c.shape);
    try testing.expectApproxEqAbs(@as(f32, 8.0), c.beats, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.75), c.depth, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.25), c.phase, 1e-4);
    try testing.expectEqual(@as(u16, 1), c.targets[0].?.track);
    try testing.expectEqual(@as(u32, 21), c.targets[0].?.param_id);
    try testing.expectApproxEqAbs(@as(f32, 1000.0), c.targets[0].?.center, 1e-4);
    try testing.expect(c.targets[1] == null);
    const cc = loaded.project.cc_bindings[0].?;
    try testing.expectEqual(@as(u7, 74), cc.cc);
    try testing.expectEqual(@as(u32, 21), cc.target.param_id);
    try testing.expect(loaded.project.cc_bindings[1] == null);
    // The load path pushes both, so the audio thread has them without a
    // further edit.
    try testing.expectEqual(@as(u16, 1), loaded.engine.controllers[2].?.targets[0].?.track);
    try testing.expectEqual(@as(u7, 74), loaded.engine.cc_bindings[0].?.cc);
}

test "every named macro changes the sound it claims to" {
    const testing = std.testing;
    const presets_mod = @import("dsp/synth_presets.zig");
    const dsp_device = @import("dsp/device.zig");

    for (presets_mod.presets) |p| {
        for (p.patch.macro_labels, 0..) |label, slot| {
            if (label.slice().len == 0) continue;
            // Both passes render the same patch from a fresh synth, so they are
            // sample-aligned: the plainest measure of "did the knob do
            // anything" is how far the two waveforms drift apart.
            const span = 24 * 1024;
            const ref = try testing.allocator.alloc(f32, span);
            defer testing.allocator.free(ref);
            var energy: [2]f64 = .{ 0, 0 };
            var diff: f64 = 0;
            for ([2]f32{ 0.0, 1.0 }, 0..) |amount, pass| {
                var rack = Rack{
                    .instrument = .{ .poly_synth = try PolySynth.init(testing.allocator, 48_000) },
                    .label = "macro",
                };
                defer rack.deinit(testing.allocator);
                var old = try applySynthPreset(testing.allocator, &rack, p, 48_000);
                old.deinit(testing.allocator);
                var chain_buf: [rack_mod.Rack.chain_cap]dsp_device.Device = undefined;
                _ = rack.chain(&chain_buf); // hands the units the mod bus
                const synth = &rack.instrument.poly_synth;
                switch (slot) {
                    0 => synth.macro1 = amount,
                    1 => synth.macro2 = amount,
                    2 => synth.macro3 = amount,
                    else => synth.macro4 = amount,
                }
                // Not full velocity: a patch that routes velocity into cutoff is
                // already at its ceiling there, which would read as a dead
                // knob when the knob is fine at any playable level.
                synth.noteOn(57, 0.6);
                var buf: [1024]f32 = undefined;
                for (0..24) |block| {
                    @memset(&buf, 0);
                    synth.processBlock(&buf);
                    for (rack.fx.units.items) |unit| unit.device().process(&buf);
                    for (buf, 0..) |s, k| {
                        energy[pass] += @as(f64, s) * s;
                        const at = block * 1024 + k;
                        if (pass == 0) ref[at] = s else diff += @abs(@as(f64, s) - ref[at]);
                    }
                }
            }
            // Mean absolute drift against the pass-0 waveform, in units of that
            // render's own RMS, so a quiet patch is judged on its own scale.
            const rms = @sqrt(energy[0] / @as(f64, span));
            const moved = (diff / @as(f64, span)) / @max(rms, 1e-9);
            errdefer std.debug.print(
                "preset '{s}' macro {d} '{s}': moved {d:.5}\n",
                .{ p.name, slot + 1, label.slice(), moved },
            );
            // A named knob is a promise. Turning it from nothing to full has
            // to do something audible - otherwise the name is a lie and the
            // route is dead, which is exactly how the FX bindings sat broken.
            try testing.expect(moved > 0.02);
        }
    }
}

const example_songs = [_][]const u8{
    "demos/night-ferry.wsj",
    "demos/shear-pin.wsj",
    "demos/curb-appeal.wsj",
    "demos/fine-print.wsj",
    "demos/paper-jam.wsj",
    "demos/paper-jam-rush.wsj",
    "demos/redial.wsj",
};

// A field the load path drops, clamps or defaults differently from what the
// save path wrote shows up here and nowhere else: every other round-trip test
// names the fields it checks, so anything unnamed is unguarded. Re-saving the
// example song and diffing it against the file itself makes the whole project
// the assertion, in both directions.
//
// Comparing two SAVES of a load would not do: a load that always produces the
// same wrong value is idempotent, so the drop would cancel out. The committed
// file is the only independent witness.
test "the example songs survive a load and re-save unchanged" {
    for (example_songs) |path| try expectDemoResave(path);
}

fn expectDemoResave(path: []const u8) !void {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const resaved_path = try project_path.getNamed("resaved.wsj");

    var session = try load(testing.allocator, testing.io, path);
    defer session.deinit();
    try save(testing.allocator, &session, testing.io, resaved_path);

    const resaved = try std.Io.Dir.cwd().readFileAlloc(testing.io, resaved_path, testing.allocator, .limited(64 << 20));
    defer testing.allocator.free(resaved);
    const original = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(64 << 20));
    defer testing.allocator.free(original);

    if (!std.mem.eql(u8, resaved, original)) {
        std.debug.print("{s}: re-saved {d} bytes, example {d} bytes\n", .{ path, resaved.len, original.len });
        for (0..@min(resaved.len, original.len)) |i| {
            if (resaved[i] != original[i]) {
                std.debug.print("first difference at byte {d}: {x} vs {x}\n", .{ i, resaved[i], original[i] });
                break;
            }
        }
        return error.ExampleDidNotRoundTrip;
    }
}

// The converter is only worth anything if a project survives it untouched:
// export and re-import at the same version has to reproduce the file byte
// for byte, or a bump would quietly change every project carried across it.
test "the example songs survive a JSON export and import unchanged" {
    for (example_songs) |path| try expectDemoConversion(path);
}

fn expectDemoConversion(path: []const u8) !void {
    const testing = std.testing;
    const original = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(64 << 20));
    defer testing.allocator.free(original);

    var json: std.Io.Writer.Allocating = .init(testing.allocator);
    defer json.deinit();
    try convert.toJson(testing.allocator, original, &json.writer);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var wsj: std.Io.Writer.Allocating = .init(testing.allocator);
    defer wsj.deinit();
    const imported = try convert.fromJson(arena.allocator(), json.written(), &wsj.writer);
    try testing.expectEqual(@as(usize, 0), imported.dropped.len);
    try testing.expectEqualSlices(u8, original, wsj.written());
}

test "a JSON import warns about frozen sources only across a format change" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    for ([_]u32{ file_version - 1, file_version }) |version| {
        const json = try std.fmt.allocPrint(aa,
            \\{{"snapshot": {{"version": {d}, "tracks": [{{"name": "Bass"}}],
            \\  "racks": [{{"content": {{"empty": {{}}}}, "frozen_state": "WSJ1"}}]}}, "audio": ""}}
        , .{version});
        var wsj: std.Io.Writer.Allocating = .init(aa);
        const imported = try convert.fromJson(aa, json, &wsj.writer);
        try testing.expectEqual(if (version == file_version) null else @as(?u32, version), imported.frozen_source_version);
    }
}

test "a JSON import defaults missing fields and reports unknown ones" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    // What an export from before a bump looks like after it: `tempo_bpm` was
    // not a field yet, `swing` no longer is.
    const json = try std.fmt.allocPrint(aa,
        \\{{"snapshot": {{"version": {d}, "swing": 0.5,
        \\  "tracks": [{{"name": "Bass", "bogus": 1}}],
        \\  "racks": [{{"content": {{"empty": {{}}}}}}]}}, "audio": ""}}
    , .{file_version});
    var wsj: std.Io.Writer.Allocating = .init(testing.allocator);
    defer wsj.deinit();
    const imported = try convert.fromJson(aa, json, &wsj.writer);
    try testing.expectEqual(@as(usize, 2), imported.dropped.len);
    try testing.expectEqualStrings("snapshot.swing", imported.dropped[0]);
    try testing.expectEqualStrings("snapshot.tracks[0].bogus", imported.dropped[1]);

    var session = try loadBytes(testing.allocator, testing.io, wsj.written());
    defer session.deinit();
    try testing.expectEqual(@as(f64, 120.0), session.project.tempo_bpm);
    try testing.expectEqualStrings("Bass", session.project.tracks.items[0].name);
}

test "shortening a clip does not move its trailing automation on the next load" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("trim.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const lane = session.arrangement.lane(0).?;
    const notes = [_]pattern_mod.Note{.{ .pitch = 60, .start_beat = 0.0, .duration_beat = 1.0 }};
    try lane.place(session.allocator, try ws_arrangement.Clip.initMelodic(session.allocator, 0, 4 * time_grid.ticks_per_beat, &notes, 4.0));
    const clip = lane.clipAt(0).?;
    try automation_mod.setPoint(session.allocator, &clip.automation.gain, 0.0, 0.0);
    try automation_mod.setPoint(session.allocator, &clip.automation.gain, 3.0, -20.0);

    // What `resizeClip` does: the span shrinks, the curve is left alone. The
    // point at beat 3 is now past the end, where `flattenClipAutomation`
    // ignores it - and where it has to stay, so growing the clip back brings
    // the curve back with it.
    clip.length_ticks = 2 * time_grid.ticks_per_beat;

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();

    const gain = loaded.arrangement.lane(0).?.clipAt(0).?.automation.gain;
    try testing.expectEqual(@as(usize, 2), gain.len);
    try testing.expectEqual(@as(f64, 3.0), gain[1].beat);
}

// A field added to `project.Track` without a matching `TrackSnap` field is
// silently dropped on save: the encoding is positional, so nothing fails, the
// value just comes back as the default. Reflection over Track rather than a
// list of fields to check, for the reason `duplicateTrack`'s own round-trip
// test gives.
test "every Track field survives a save and load" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("track.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const g = try session.addGroup("bus");
    const t = &session.project.tracks.items[0];
    t.gain_db = -7.25;
    t.pan = -0.625;
    t.muted = true;
    t.soloed = true;
    t.color = 5;
    t.sends[0] = .{ .target = .master, .level = 0.375, .pre_fader = true };
    session.assignTrackGroup(0, g);
    const before = session.project.tracks.items[0];

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    const after = loaded.project.tracks.items[0];

    inline for (@typeInfo(project_mod.Track).@"struct".fields) |f| {
        if (comptime std.mem.eql(u8, f.name, "name")) {
            try testing.expectEqualStrings(before.name, after.name);
        } else {
            try testing.expectEqual(@field(before, f.name), @field(after, f.name));
        }
    }
}

// The Project-level counterpart to "every Track field survives a save and
// load", and for the same reason: positional encoding means a field with no
// snapshot slot comes back as its default rather than failing. The
// collections are compared by length - their contents have round-trip tests
// of their own - and `allocator` is not project data.
test "every Project field survives a save and load" {
    const testing = std.testing;
    var project_path = TestProjectPath.init();
    defer project_path.deinit();
    const wsj_path = try project_path.getNamed("project.wsj");

    var session = try Session.initDefault(testing.allocator);
    defer session.deinit();
    const p = &session.project;
    p.sample_rate = 44_100;
    p.tempo_bpm = 137.5;
    p.scale = .{ .root = 3, .kind = .dorian };
    p.tuning = tuning_mod.Preset.just_major.tuning(3);
    p.beats_per_bar = 31;
    p.meter_denominator = 8;
    p.loop_enabled = true;
    p.loop_start_bar = 2;
    p.loop_end_bar = 6;
    // Not set by hand: `next_audio_source_id` is derived, bumped past every
    // id `addAudioSourceWithId` restores, so a real source is what proves it
    // comes back right rather than colliding with what was loaded. The clip
    // matters too - saving drops any source no clip refers to.
    try p.addAudioSourceWithId(5, "kick.wav", 48_000, 1, &.{ 0.25, -0.25 });
    try session.arrangement.lane(0).?.place(testing.allocator, ws_arrangement.Clip.initAudio(0, 32, .{
        .source_id = 5,
        .source_start_frame = 0,
        .source_length_frames = 2,
    }));
    try p.setTempoPoint(.{ .beat = 4, .bpm = 90 });
    try p.setMeterPoint(.{ .beat = 8, .numerator = 3, .denominator = 4 });
    try p.setSection(128, "verse");
    const before = session.project;

    var loaded = try testRoundTrip(&session, wsj_path);
    defer loaded.deinit();
    const after = loaded.project;
    try testing.expectEqual(@as(u32, 6), after.next_audio_source_id);

    inline for (@typeInfo(project_mod.Project).@"struct".fields) |f| {
        const T = @TypeOf(@field(before, f.name));
        if (comptime std.mem.eql(u8, f.name, "allocator")) {
            // Not project data.
        } else if (comptime std.mem.eql(u8, f.name, "name")) {
            try testing.expectEqualStrings(before.name, after.name);
        } else if (comptime @typeInfo(T) == .@"struct" and @hasField(T, "items")) {
            try testing.expectEqual(@field(before, f.name).items.len, @field(after, f.name).items.len);
        } else {
            try testing.expectEqual(@field(before, f.name), @field(after, f.name));
        }
    }
}
