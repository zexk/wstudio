//! Offline session rendering shared by frontends and command-line export.

const std = @import("std");
const types = @import("core/types.zig");
const engine_mod = @import("audio/engine.zig");
const dsp = @import("dsp/device.zig");
const time_grid = @import("time_grid.zig");
const wav = @import("core/wav.zig");
const audio_file = @import("core/audio_file.zig");
const persist_load = @import("persist/load.zig");
const project_magic = @import("persist/types.zig").bundle_magic;
const Session = @import("session.zig").Session;
const OfflineBlock = @import("plugin_host/bridge.zig").OfflineBlock;

pub const Range = struct {
    start_frame: u64,
    total_frames: u64,
    has_loop_region: bool,
    /// Repeat the pattern's tempo map while warming up its effects.
    repeat_frames: u64 = 0,
    /// Frames of actual musical content, before the trailing `tail_seconds`
    /// padding `range()` adds for FX decay - see `writeWav`'s use of this to
    /// stop the transport once content ends. Equal to `total_frames` when
    /// there's no tail (`content_frames` was left out entirely until this
    /// field existed, so every frame of the render kept driving the pattern
    /// player - a tail longer than the gap to the loop's own next repeat,
    /// the ordinary case at fast tempos with the ~2s default tail, played a
    /// fresh cycle of real notes instead of a decay, audibly the loop's own
    /// first bar again tacked onto the end).
    content_frames: u64,
};

/// Prefix one-based track index, then reduce name to filesystem-safe chars.
/// Index keeps cloned or identically named tracks from overwriting each other.
pub fn stemName(buf: []u8, name: []const u8, index: usize) []const u8 {
    const prefix = std.fmt.bufPrint(buf, "{d}-", .{index + 1}) catch return buf[0..0];
    var len: usize = prefix.len;
    for (name) |c| {
        if (len >= buf.len) break;
        buf[len] = switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', ' ' => c,
            else => '_',
        };
        len += 1;
    }
    if (len == prefix.len) {
        const fallback = "track";
        const end = @min(len + fallback.len, buf.len);
        @memcpy(buf[len..end], fallback[0 .. end - len]);
        len = end;
    }
    return buf[0..len];
}

/// The offline owner can switch all solos without overflowing the realtime
/// command queue. A soloed bus would otherwise mix into every stem.
pub fn soloStem(session: *Session, selected: ?usize) void {
    const engine = session.engine;
    engine.drainControls();
    for (session.project.tracks.items, 0..) |track, i| {
        const state = engine.trackAt(@intCast(i));
        state.soloed = if (selected) |solo| i == solo else track.soloed;
        state.skip_in_stem = selected != null and !state.soloed and canSkipStemRack(session, i);
    }
    for (&session.groups, &engine.groups) |group, *bus|
        bus.soloed = selected == null and group != null and group.?.soloed;
}

/// Keep hosted devices and moving parameters running. Their state can
/// affect the next pass or the latency of this one, even when inaudible.
fn canSkipStemRack(session: *const Session, ti: usize) bool {
    const rack = session.racks.items[ti];
    switch (rack.instrument) {
        .clap, .vst3 => return false,
        .poly_synth => |*s| for (&s.mod_matrix) |row| {
            if (row.source != .none and row.fx_instance_id != 0) return false;
        },
        else => {},
    }
    for (rack.fx.units.items) |unit| {
        if (unit.payload == .clap or unit.payload == .vst3) return false;
    }
    for (&session.engine.automation[ti].synth_slots) |*slot| {
        if (slot.active.load(.acquire)) return false;
    }
    for (&session.engine.controllers) |maybe| {
        const ctrl = maybe orelse continue;
        for (ctrl.targets) |target| {
            if (target != null and target.?.track == ti) return false;
        }
    }
    return true;
}

pub fn contentBeats(session: *const Session) f64 {
    var max_beats: f64 = 0;
    for (0..session.racks.items.len) |track| max_beats = @max(max_beats, trackContentBeats(session, track));
    return max_beats;
}

pub fn trackContentBeats(session: *const Session, track: usize) f64 {
    if (track >= session.racks.items.len) return 0;
    const rack = session.racks.items[track];
    if (rack.pattern_player) |pp| return pp.length_beats;
    return switch (rack.instrument) {
        .drum_machine => |*dm| @as(f64, @floatFromInt(dm.step_count)) / @as(f64, @floatFromInt(dm.steps_per_beat)),
        .slicer => |*sl| @as(f64, @floatFromInt(sl.step_count)) / @as(f64, @floatFromInt(sl.steps_per_beat)),
        else => 0,
    };
}

pub fn contentFrames(session: *const Session) u64 {
    const beats = if (session.song_mode) time_grid.tickToBeat(session.arrangement.lengthTicks()) else contentBeats(session);
    var end = session.project.framesAtBeat(beats);
    // Frozen and flattened loops play to the source boundary. Going through
    // ticks or even fractional beats can lose their last frame.
    for (session.racks.items, 0..) |rack, i| {
        if (!rack.rendered_loop) continue;
        const lane = session.engine.trackAt(@intCast(i)).audio_lane orelse continue;
        for (lane.regions) |region| end = @max(end, region.end_frame);
    }
    return end;
}

pub fn range(session: *const Session, tail_seconds: f32) Range {
    const loop = session.engine.loopSelection();
    const has_loop_region = loop.enabled and loop.end_frames > loop.start_frames;
    const start_frame: u64 = if (has_loop_region) loop.start_frames else 0;
    const content_frames: u64 = if (has_loop_region)
        loop.end_frames - loop.start_frames
    else
        @max(session.project.framesAtBeat(1), contentFrames(session));
    return .{
        .start_frame = start_frame,
        .total_frames = content_frames +| types.secondsToFrames(tail_seconds, session.project.sample_rate),
        .has_loop_region = has_loop_region,
        .content_frames = content_frames,
    };
}

/// Render from `start_frame`, then restore transport and device state.
/// Caller must own engine; frontends park realtime audio first.
pub fn render(session: *Session, buffer: []types.Sample, start_frame: u64) OfflineBlock.Error!void {
    const frames = buffer.len / engine_mod.channels;
    var run = RenderRun.begin(session, .{
        .start_frame = start_frame,
        .total_frames = frames,
        .content_frames = frames,
        .has_loop_region = false,
    }, null);
    defer run.finish();
    try run.fill(buffer);
}

/// Render one track after its rack, before mixer routing. Used by freeze and
/// flatten so track gain/pan, sends, groups, and master FX remain editable.
pub fn renderTrack(session: *Session, track: u16, buffer: []types.Sample, bounce_range: Range) OfflineBlock.Error!void {
    var run = RenderRun.begin(session, bounce_range, track);
    defer run.finish();
    run.frames_left = buffer.len / engine_mod.channels;
    try run.fill(buffer);
}

/// Render into `encoder`, which owns the output format. Same transport
/// handling and same tail rule as `writeWav` - see its comments.
pub fn writeEncoded(
    session: *Session,
    encoder: *audio_file.Encoder,
    bounce_range: Range,
) (audio_file.Encoder.Error || OfflineBlock.Error)!void {
    var run = RenderRun.begin(session, bounce_range, null);
    defer run.finish();

    var block: [types.default_block_frames * engine_mod.channels]types.Sample = undefined;
    while (try run.next(&block)) |samples| try encoder.writeSamples(samples);
}

const ParameterRange = struct {
    initial: ?f32 = null,
    maximum: ?f32 = null,
};

/// Offline ownership lets us inspect the published curves before processing.
fn parameterRange(session: *const Session, ti: usize, instance: u32, param: u32, beat: f64) ParameterRange {
    const engine = session.engine;
    var result: ParameterRange = .{};
    for (&engine.automation[ti].synth_slots) |*slot| {
        if (!slot.active.load(.acquire) or slot.instance_id.load(.acquire) != instance or slot.param_id.load(.acquire) != param) continue;
        result.initial = slot.curve.valueAt(beat);
        for (slot.curve.points) |point| result.maximum = @max(result.maximum orelse point.value, point.value);
    }
    for (&engine.controllers) |maybe| {
        const ctrl = maybe orelse continue;
        for (ctrl.targets) |target| {
            const t = target orelse continue;
            if (t.track != ti or t.instance_id != instance or t.param_id != param) continue;
            result.initial = t.valueFor(ctrl.valueAt(beat));
            result.maximum = @max(result.maximum orelse t.hi, t.hi);
        }
    }
    // A synth modulation row can move a parameter through its full range.
    const rack = session.racks.items[ti];
    if (rack.instrument == .poly_synth) {
        for (&rack.instrument.poly_synth.mod_matrix) |row| {
            if (row.fx_instance_id == instance and row.dest == param and row.source != .none) result.maximum = std.math.floatMax(f32);
        }
    }
    return result;
}

fn prepareLatency(session: *Session, start_frame: u64) void {
    const beat = session.engine.transport.beatsAtFrames(start_frame);
    for (session.racks.items, 0..) |rack, ti| {
        for (rack.fx.units.items) |unit| switch (unit.payload) {
            .limiter => |*lim| {
                const lookahead = parameterRange(session, ti, unit.instance_id, 2, beat).maximum;
                const true_peak = parameterRange(session, ti, unit.instance_id, 3, beat).maximum;
                if (lookahead != null or true_peak != null)
                    lim.prepareRender(lookahead orelse lim.lookahead_ms, true_peak orelse lim.true_peak);
            },
            inline .sat, .tape => |*effect, kind| {
                const mix_id = if (kind == .sat) 2 else 4;
                if (parameterRange(session, ti, unit.instance_id, mix_id, beat).maximum != null)
                    effect.render_mix = .{ .saved = effect.mix };
            },
            .pitch_shift => |*pitch| {
                var initial: [4]?f32 = undefined;
                var automated = false;
                for (&initial, 0..) |*value, param| {
                    const control = parameterRange(session, ti, unit.instance_id, @intCast(param), beat);
                    value.* = control.initial;
                    automated = automated or control.maximum != null;
                }
                if (automated) pitch.prepareRender(initial);
            },
            else => {},
        };
    }
}

/// One offline render in progress: the transport state to put back, and how
/// far through the range we are. Shared by every `write*` below so the tail
/// rule and the restore live in one place.
const RenderRun = struct {
    session: *Session,
    isolated_track: ?u16,
    was_playing: bool,
    saved_pos: u64,
    was_looping: bool,
    saved_loop_start: u64,
    saved_loop_end: u64,
    frames_left: u64,
    frames_rendered: u64 = 0,
    content_left: u64,
    discard_frames: u64,

    fn begin(session: *Session, bounce_range: Range, isolated_track: ?u16) RenderRun {
        const engine = session.engine;
        // A pending live stop, seek or loop must not override the first block.
        engine.drainControls();
        resetDevices(session);
        engine.limiter.reset();
        prepareLatency(session, bounce_range.start_frame);
        var run: RenderRun = .{
            .session = session,
            .isolated_track = isolated_track,
            .was_playing = engine.transport.playing,
            .saved_pos = engine.transport.position_frames,
            .was_looping = engine.transport.loop_enabled,
            .saved_loop_start = engine.transport.loop_start_frames,
            .saved_loop_end = engine.transport.loop_end_frames,
            .frames_left = bounce_range.total_frames,
            .content_left = bounce_range.content_frames,
            .discard_frames = 0,
        };
        engine.transport.loop_enabled = bounce_range.repeat_frames != 0;
        if (engine.transport.loop_enabled) {
            engine.transport.loop_start_frames = bounce_range.start_frame;
            engine.transport.loop_end_frames = bounce_range.start_frame +| bounce_range.repeat_frames;
        }
        engine.transport.seekFrames(bounce_range.start_frame);
        engine.transport.play();
        engine.prepareLatencyAutomation(engine.transport.positionBeats());
        run.discard_frames = if (isolated_track) |track| engine.trackLatencyFrames(track) else engine.mixLatencyFrames();
        return run;
    }

    fn fill(self: *RenderRun, buffer: []types.Sample) OfflineBlock.Error!void {
        var block: [types.default_block_frames * engine_mod.channels]types.Sample = undefined;
        var offset: usize = 0;
        while (try self.next(&block)) |samples| {
            @memcpy(buffer[offset..][0..samples.len], samples);
            offset += samples.len;
        }
    }

    /// Renders the next block into `block`, or null once the range is done.
    fn next(self: *RenderRun, block: []types.Sample) OfflineBlock.Error!?[]types.Sample {
        if (self.frames_left == 0) return null;
        const engine = self.session.engine;
        // Once content ends, stop the transport instead of letting it keep
        // rolling through the tail: `PatternPlayer.processBlock` fires new
        // notes purely off transport position with no idea "tail" means
        // decay-only, so a tail_seconds long enough to reach the loop's own
        // next repeat (routine at fast tempos with the ~2s default) played
        // a fresh bar of real notes, not silence - stopping sends every
        // sounding note its note-off (release stage, not an abrupt cut) and
        // freezes position so nothing new fires, while FX/envelope tails
        // still ring out normally since processing continues either way.
        // A block that straddles the content end is cut short at it, so the
        // transport stops exactly there. Checked once per full block, a note
        // just past the end but inside that block still fired.
        if (self.content_left == 0) engine.transport.stop();
        var frames: usize = @intCast(@min(self.frames_left +| self.discard_frames, types.default_block_frames));
        if (self.content_left > 0) frames = @intCast(@min(frames, self.content_left));
        const samples = block[0 .. frames * engine_mod.channels];
        var status: OfflineBlock = .{};
        status.begin();
        engine.processOffline(self.isolated_track, samples);
        try status.finish();
        self.content_left -|= frames;

        // Discard the pipeline delay without spending the output budget.
        // The extra frames drain after the original content boundary.
        const skip: usize = @intCast(@min(frames, self.discard_frames));
        self.discard_frames -= skip;
        self.frames_left -= frames - skip;
        self.frames_rendered += frames - skip;
        return samples[skip * engine_mod.channels ..];
    }

    fn finish(self: *RenderRun) void {
        const engine = self.session.engine;
        resetDevices(self.session);
        engine.limiter.reset();
        engine.transport.seekFrames(self.saved_pos);
        engine.transport.loop_enabled = self.was_looping;
        engine.transport.loop_start_frames = self.saved_loop_start;
        engine.transport.loop_end_frames = self.saved_loop_end;
        if (self.was_playing) engine.transport.play() else engine.transport.stop();
    }
};

/// Render directly to PCM WAV using one fixed audio block of memory.
pub fn writeWav(session: *Session, writer: *std.Io.Writer, bounce_range: Range, bit_depth: wav.BitDepth) (wav.WriteError || OfflineBlock.Error)!void {
    const frame_count = std.math.cast(usize, bounce_range.total_frames) orelse return error.FileTooLarge;
    const sample_count = std.math.mul(usize, frame_count, engine_mod.channels) catch return error.FileTooLarge;

    var run = RenderRun.begin(session, bounce_range, null);
    defer run.finish();

    var wav_writer = try wav.StreamWriter.init(writer, session.project.sample_rate, engine_mod.channels, sample_count, bit_depth);
    var block: [types.default_block_frames * engine_mod.channels]types.Sample = undefined;
    while (try run.next(&block)) |samples| try wav_writer.writeSamples(samples);
    try wav_writer.finish();
}

/// A WAV render that advances one block per `step`, so a frontend can keep
/// drawing while a long one runs. Streams to a sibling temporary file that
/// `commit` moves into place; `destroy` without a commit leaves nothing
/// behind. The caller owns the engine from `create` to `destroy`.
pub const WavRender = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    file: std.Io.File.Atomic,
    file_buffer: [8192]u8,
    file_writer: std.Io.File.Writer,
    wav_writer: wav.StreamWriter,
    run: RenderRun,

    /// On the heap: `wav_writer` and `file_writer` point into the struct.
    pub fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        session: *Session,
        bounce_range: Range,
        bit_depth: wav.BitDepth,
    ) !*WavRender {
        if (try persist_load.isProjectFile(io, path)) return error.RefusingToOverwriteProject;
        const frame_count = std.math.cast(usize, bounce_range.total_frames) orelse return error.FileTooLarge;
        const sample_count = std.math.mul(usize, frame_count, engine_mod.channels) catch return error.FileTooLarge;

        const self = try allocator.create(WavRender);
        errdefer allocator.destroy(self);
        const own_path = try allocator.dupe(u8, path);
        errdefer allocator.free(own_path);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .path = own_path,
            .file = try std.Io.Dir.cwd().createFileAtomic(io, own_path, .{ .replace = true }),
            .file_buffer = undefined,
            .file_writer = undefined,
            .wav_writer = undefined,
            .run = undefined,
        };
        errdefer self.file.deinit(io);
        self.file_writer = self.file.file.writer(io, &self.file_buffer);
        self.wav_writer = try .init(&self.file_writer.interface, session.project.sample_rate, engine_mod.channels, sample_count, bit_depth);
        self.run = .begin(session, bounce_range, null);
        return self;
    }

    /// Render one block. False once the whole range is written.
    pub fn step(self: *WavRender) !bool {
        var block: [types.default_block_frames * engine_mod.channels]types.Sample = undefined;
        const samples = (try self.run.next(&block)) orelse return false;
        try self.wav_writer.writeSamples(samples);
        return true;
    }

    /// 0 to 1.
    pub fn progress(self: *const WavRender) f32 {
        const total = self.run.frames_rendered + self.run.frames_left;
        return @as(f32, @floatFromInt(self.run.frames_rendered)) / @as(f32, @floatFromInt(@max(total, 1)));
    }

    pub fn commit(self: *WavRender) !void {
        try self.wav_writer.finish();
        try self.file_writer.interface.flush();
        try self.file.file.sync(self.io);
        try self.file.replace(self.io);
    }

    pub fn destroy(self: *WavRender) void {
        self.run.finish();
        self.file.deinit(self.io);
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }
};

/// Stream to sibling temporary file, then replace destination atomically.
/// The path's extension picks the format: `.flac` and `.ogg` go through
/// libsndfile, anything else is a PCM WAV.
pub fn writeFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    session: *Session,
    bounce_range: Range,
    bit_depth: wav.BitDepth,
) !void {
    if (try persist_load.isProjectFile(io, path)) return error.RefusingToOverwriteProject;

    const encoding = audio_file.Encoding.fromPath(path) orelse {
        const render_job = try WavRender.create(allocator, io, path, session, bounce_range, bit_depth);
        defer render_job.destroy();
        while (try render_job.step()) {}
        return render_job.commit();
    };

    // Encoded formats are produced whole before anything is written, since
    // libsndfile patches its headers by seeking backwards; the encoder holds
    // the compressed bitstream, not the render, so the cost is the size of
    // the output file.
    const encoded: []u8 = blk: {
        var encoder: audio_file.Encoder = undefined;
        try encoder.init(allocator, encoding, session.project.sample_rate, engine_mod.channels, @intFromEnum(bit_depth));
        errdefer encoder.deinit(allocator);
        try writeEncoded(session, &encoder, bounce_range);
        break :blk try encoder.finish(allocator);
    };
    defer allocator.free(encoded);

    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, encoded);
    try file.file.sync(io);
    try file.replace(io);
}

fn resetDevices(session: *Session) void {
    var buf: [@import("rack.zig").Rack.chain_cap]dsp.Device = undefined;
    for (session.racks.items) |rack| {
        for (rack.chain(&buf)) |dev| dev.reset();
    }
    var fx_buf: [@import("rack.zig").Fx.max_units]dsp.Device = undefined;
    for (&session.groups) |*slot| if (slot.*) |*group| {
        for (group.fx.chain(&fx_buf)) |dev| dev.reset();
    };
    for (session.master_fx.chain(&fx_buf)) |dev| dev.reset();
    session.engine.clearDelays();
}

test "export preserves WAV and encoded destinations on a late disk error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    const selection: Range = .{ .start_frame = 0, .total_frames = 256, .content_frames = 256, .has_loop_region = false };
    var io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.fileSync = struct {
        fn fail(_: ?*anyopaque, _: std.Io.File) std.Io.File.SyncError!void {
            return error.NoSpaceLeft;
        }
    }.fail;
    io.vtable = &vtable;
    for ([_][]const u8{ "mix.wav", "mix.flac", "mix.ogg" }) |name| {
        var buf: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, name });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "first mix" });
        writeFile(std.testing.allocator, io, path, &session, selection, .pcm16) catch |err| switch (err) {
            error.UnsupportedEncoding => continue,
            error.NoSpaceLeft => {
                const data = try tmp.dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(32));
                defer std.testing.allocator.free(data);
                try std.testing.expectEqualStrings("first mix", data);
                continue;
            },
            else => return err,
        };
        return error.MissingSync;
    }
}

test "bounce keeps every source frame aligned through automated latency changes" {
    const allocator = std.testing.allocator;
    var session = try Session.initDefaultWithSampleRate(allocator, 48_000);
    defer session.deinit();
    const engine = session.engine;
    const parallel = try session.addTrack("dry");
    const rack = session.racks.items[0];
    const fx = try rack.fx.insert(allocator, 0, .limiter, 48_000);
    session.syncTrackChain(0, rack);
    engine.setTrackSynthParam(0, 0, fx.instance_id, 2, &.{
        .{ .beat = 0, .value = 0, .curve = .hold },
        .{ .beat = 0.032, .value = 10, .curve = .hold },
        .{ .beat = 0.064, .value = 0 },
    });
    engine.setTrackSynthParam(0, 1, fx.instance_id, 3, &.{
        .{ .beat = 0, .value = 1, .curve = .hold },
        .{ .beat = 0.016, .value = 0, .curve = .hold },
        .{ .beat = 0.08, .value = 1 },
    });
    var source: [2305]types.Sample = undefined;
    for (&source, 0..) |*s, i| s.* = @as(f32, @floatFromInt(i % 251 + 1)) / 1024;
    for ([_]u16{ 0, parallel }) |ti| {
        engine.trackAt(ti).pan = if (ti == 0) -1 else 1;
        engine.setTrackAudioRegions(ti, &.{.{
            .start_frame = 0,
            .end_frame = source.len,
            .source_start_frame = 0,
            .source_length_frames = source.len,
            .source_sample_rate = 48_000,
            .channel_count = 1,
            .samples = &source,
        }});
    }
    var out: [source.len * engine_mod.channels]types.Sample = undefined;
    for (0..2) |_| {
        try render(&session, &out, 0);
        for (source, 0..) |sample, i| {
            try std.testing.expectApproxEqAbs(sample, out[2 * i], 1e-6);
            try std.testing.expectApproxEqAbs(sample, out[2 * i + 1], 1e-6);
        }
        try std.testing.expectEqual(0, engine.trackLatencyFrames(0));
    }
    try renderTrack(&session, 0, &out, .{ .start_frame = 0, .content_frames = source.len, .total_frames = source.len, .has_loop_region = false });
    for (source, 0..) |sample, i| try std.testing.expectEqual(sample, out[i * engine_mod.channels]);
}

test "bounce applies automated latency to the detector without repeating the signal" {
    const allocator = std.testing.allocator;
    var session = try Session.initDefaultWithSampleRate(allocator, 48_000);
    defer session.deinit();
    const engine = session.engine;
    const rack = session.racks.items[0];
    const fx = try rack.fx.insert(allocator, 0, .limiter, 48_000);
    fx.payload.limiter.ceiling = 0.5;
    fx.payload.limiter.release_ms = 1;
    session.syncTrackChain(0, rack);
    engine.setTrackSynthParam(0, 0, fx.instance_id, 2, &.{
        .{ .beat = 0, .value = 0, .curve = .hold },
        .{ .beat = 0.032, .value = 10, .curve = .hold },
        .{ .beat = 0.064, .value = 0 },
    });
    var source = [_]types.Sample{0.125} ** 2305;
    source[500] = 1;
    source[1300] = 1;
    source[1738] = 1;
    engine.trackAt(0).pan = -1;
    engine.setTrackAudioRegions(0, &.{.{
        .start_frame = 0,
        .end_frame = source.len,
        .source_start_frame = 0,
        .source_length_frames = source.len,
        .source_sample_rate = 48_000,
        .channel_count = 1,
        .samples = &source,
    }});
    var out: [source.len * engine_mod.channels]types.Sample = undefined;
    try render(&session, &out, 0);
    for ([_]usize{ 500, 1300, 1738 }) |frame| try std.testing.expectEqual(0.5, out[2 * frame]);
    try std.testing.expectEqual(0.125, out[2 * 499]);
    try std.testing.expect(out[2 * 819] > 0.12);
    try std.testing.expectEqual(0.0625, out[2 * 820]);
    try std.testing.expectEqual(0.0625, out[2 * 1535]);
    try std.testing.expect(out[2 * 1737] > 0.12);
}

test "bounce settles a pending bypass before measuring latency" {
    const allocator = std.testing.allocator;
    var session = try Session.initDefaultWithSampleRate(allocator, 48_000);
    defer session.deinit();
    const rack = session.racks.items[0];
    const fx = try rack.fx.insert(allocator, 0, .limiter, 48_000);
    fx.payload.limiter.lookahead_ms = 10;
    session.syncTrackChain(0, rack);
    const engine = session.engine;
    engine.trackAt(0).pan = -1;
    engine.setTrackAudioRegions(0, &.{.{
        .start_frame = 0,
        .end_frame = 3,
        .source_start_frame = 0,
        .source_length_frames = 3,
        .source_sample_rate = 48_000,
        .channel_count = 1,
        .samples = &.{ 0.25, 0, -0.5 },
    }});
    var out: [6]types.Sample = undefined;
    for ([_]bool{ true, false }) |bypassed| {
        fx.bypassed = bypassed;
        try render(&session, &out, 0);
        try std.testing.expectEqual(0.25, out[0]);
        try std.testing.expectEqual(-0.5, out[4]);
    }
}

fn checkAutomatedMix(comptime kind: @import("rack.zig").FxKind, mix_id: u32) !void {
    const allocator = std.testing.allocator;
    var session = try Session.initDefaultWithSampleRate(allocator, 48_000);
    defer session.deinit();
    const engine = session.engine;
    const rack = session.racks.items[0];
    const fx = try rack.fx.insert(allocator, 0, kind, 48_000);
    const effect = &@field(fx.payload, @tagName(kind));
    effect.mix = 0;
    if (kind == .pitch_shift) effect.semitones = 7;
    session.syncTrackChain(0, rack);
    engine.setTrackSynthParam(0, 0, fx.instance_id, mix_id, &.{
        .{ .beat = 0, .value = 0, .curve = .hold },
        .{ .beat = 0.032, .value = 1, .curve = .hold },
        .{ .beat = 0.064, .value = 0 },
    });
    var source = [_]types.Sample{0} ** 2305;
    for ([_]usize{ 0, 767, 1024, 1536, source.len - 1 }) |i| source[i] = 0.25;
    engine.trackAt(0).pan = -1;
    engine.setTrackAudioRegions(0, &.{.{
        .start_frame = 0,
        .end_frame = source.len,
        .source_start_frame = 0,
        .source_length_frames = source.len,
        .source_sample_rate = 48_000,
        .channel_count = 1,
        .samples = &source,
    }});
    var out: [source.len * engine_mod.channels]types.Sample = undefined;
    try render(&session, &out, 0);
    for (source, 0..) |sample, i| {
        if (i < 768 or i >= 1536) try std.testing.expectEqual(sample, out[2 * i]);
    }
    try std.testing.expect(out[2 * 1024] != source[1024]);
    try std.testing.expectEqual(0, engine.trackLatencyFrames(0));
}

test "automated mix keeps dry tape frames aligned" {
    try checkAutomatedMix(.tape, 4);
}

test "automated mix keeps dry saturator frames aligned" {
    try checkAutomatedMix(.sat, 2);
}

test "automated mix keeps dry pitch shifter frames aligned" {
    try checkAutomatedMix(.pitch_shift, 3);
}

test "automated pitch shifter returns to unity without dropping the wet section" {
    const allocator = std.testing.allocator;
    var session = try Session.initDefaultWithSampleRate(allocator, 48_000);
    defer session.deinit();
    const engine = session.engine;
    const rack = session.racks.items[0];
    const fx = try rack.fx.insert(allocator, 0, .pitch_shift, 48_000);
    session.syncTrackChain(0, rack);
    engine.setTrackSynthParam(0, 0, fx.instance_id, 0, &.{
        .{ .beat = 0, .value = 0, .curve = .hold },
        .{ .beat = 0.128, .value = 7, .curve = .hold },
        .{ .beat = 0.384, .value = 0 },
    });
    var source = [_]types.Sample{0} ** 12289;
    for (&source, 0..) |*s, i| s.* = 0.25 * @sin(@as(f32, @floatFromInt(i)) * 0.1);
    engine.trackAt(0).pan = -1;
    engine.setTrackAudioRegions(0, &.{.{
        .start_frame = 0,
        .end_frame = source.len,
        .source_start_frame = 0,
        .source_length_frames = source.len,
        .source_sample_rate = 48_000,
        .channel_count = 1,
        .samples = &source,
    }});
    var out: [source.len * engine_mod.channels]types.Sample = undefined;
    try render(&session, &out, 0);
    for (source, 0..) |sample, i| {
        if (i < 3072 or i >= 9216) try std.testing.expectEqual(sample, out[2 * i]);
    }
    try std.testing.expect(std.mem.max(f32, out[2 * 3072 .. 2 * 3840]) > 0.01);
    try std.testing.expectEqual(0, engine.trackLatencyFrames(0));
}

test "bounce compensates audio tracks added after a latent insert" {
    const allocator = std.testing.allocator;
    var session = try Session.initDefaultWithSampleRate(allocator, 48_000);
    defer session.deinit();
    const rack = session.racks.items[0];
    const fx = try rack.fx.insert(allocator, 0, .limiter, 48_000);
    fx.payload.limiter.lookahead_ms = 10;
    session.syncTrackChain(0, rack);
    const dry = try session.addTrack("dry");
    try session.setInstrument(dry, .audio);
    const engine = session.engine;
    engine.trackAt(dry).pan = -1;
    engine.setTrackAudioRegions(dry, &.{.{
        .start_frame = 0,
        .end_frame = 3,
        .source_start_frame = 0,
        .source_length_frames = 3,
        .source_sample_rate = 48_000,
        .channel_count = 1,
        .samples = &.{ 0.25, 0, -0.5 },
    }});
    var out: [3 * engine_mod.channels]types.Sample = undefined;
    try render(&session, &out, 0);
    try std.testing.expectEqual(0.25, out[0]);
    try std.testing.expectEqual(-0.5, out[4]);
}

test "bounce applies track, send, group and master automation to compensated samples" {
    const allocator = std.testing.allocator;
    var session = try Session.initDefaultWithSampleRate(allocator, 48_000);
    defer session.deinit();
    const engine = session.engine;
    const rack = session.racks.items[0];
    const track_fx = try rack.fx.insert(allocator, 0, .limiter, 48_000);
    track_fx.payload.limiter.lookahead_ms = 10;
    session.syncTrackChain(0, rack);
    const group = try session.addGroup("rhythm");
    const bus_fx = try session.groups[group].?.fx.insert(allocator, 0, .limiter, 48_000);
    bus_fx.payload.limiter.lookahead_ms = 2;
    session.syncGroupChain(group);
    session.assignTrackGroup(0, group);
    session.setTrackSend(0, 0, .master, -6, false);
    const master_fx = try session.master_fx.insert(allocator, 0, .limiter, 48_000);
    master_fx.payload.limiter.lookahead_ms = 1;
    session.syncMasterChain();
    const source = [_]f32{0.25} ** 1025;
    engine.trackAt(0).pan = -1;
    engine.setTrackAudioRegions(0, &.{.{
        .start_frame = 0,
        .end_frame = source.len,
        .source_start_frame = 0,
        .source_length_frames = source.len,
        .source_sample_rate = 48_000,
        .channel_count = 1,
        .samples = &source,
    }});
    engine.setTrackAutomation(0, .gain, &.{
        .{ .beat = 0, .value = 1, .curve = .hold },
        .{ .beat = 0.008, .value = 0.5 },
    });
    engine.setMixAutomation(.{ .group_gain = group }, &.{
        .{ .beat = 0, .value = 1, .curve = .hold },
        .{ .beat = 0.016, .value = 0.5 },
    });
    engine.setMixAutomation(.{ .send_level = .{ .track = 0, .slot = 0 } }, &.{
        .{ .beat = 0, .value = 0, .curve = .hold },
        .{ .beat = 0.024, .value = 0.25 },
    });
    engine.setMixAutomation(.master_gain, &.{
        .{ .beat = 0, .value = 1, .curve = .hold },
        .{ .beat = 0.032, .value = 0.5 },
    });

    var out: [source.len * engine_mod.channels]types.Sample = undefined;
    try render(&session, &out, 0);
    for (0..source.len) |i| {
        const track: f32 = if (i < 192) 0.25 else 0.125;
        const bus: f32 = if (i < 384) 1 else 0.5;
        const send: f32 = if (i < 576) 0 else 0.25;
        const master: f32 = if (i < 768) 1 else 0.5;
        try std.testing.expectEqual(track * (bus + send) * master, out[2 * i]);
    }
}

test "range uses longest pattern and preserves loop selection" {
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    session.racks.items[0].pattern_player.?.length_beats = 8;

    try std.testing.expectEqual(@as(u64, 192_000), range(&session, 0).total_frames);

    session.engine.transport.loop_enabled = true;
    session.engine.transport.loop_start_frames = 12_000;
    session.engine.transport.loop_end_frames = 36_000;
    const selected = range(&session, 0);
    try std.testing.expectEqual(@as(u64, 12_000), selected.start_frame);
    try std.testing.expectEqual(@as(u64, 24_000), selected.total_frames);
}

test "range follows loop and tempo edits before the next audio callback" {
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    session.project.loop_enabled = true;
    session.project.loop_start_bar = 1;
    session.project.loop_end_bar = 2;
    session.setSongMode(true);
    const selected = range(&session, 0);
    try std.testing.expectEqual(96_000, selected.start_frame);
    try std.testing.expectEqual(96_000, selected.content_frames);

    var buffer: [256 * engine_mod.channels]types.Sample = undefined;
    session.engine.process(&buffer);
    session.project.tempo_bpm = 60;
    _ = session.engine.send(.{ .set_tempo = 60 });
    session.setSongMode(false);
    const pattern = range(&session, 0);
    try std.testing.expect(!pattern.has_loop_region);
    try std.testing.expectEqual(192_000, pattern.content_frames);
}

test "bounce removes route and master latency without losing the last frame" {
    const allocator = std.testing.allocator;
    var session = try Session.initDefaultWithSampleRate(allocator, 48_000);
    defer session.deinit();
    const engine = session.engine;
    const rack = session.racks.items[0];
    const track_fx = try rack.fx.insert(allocator, 0, .limiter, 48_000);
    track_fx.payload.limiter.lookahead_ms = 10;
    session.syncTrackChain(0, rack);
    const group = try session.addGroup("drums");
    const bus_fx = try session.groups[group].?.fx.insert(allocator, 0, .limiter, 48_000);
    bus_fx.payload.limiter.lookahead_ms = 2;
    session.syncGroupChain(group);
    session.assignTrackGroup(0, group);
    const master_fx = try session.master_fx.insert(allocator, 0, .limiter, 48_000);
    master_fx.payload.limiter.lookahead_ms = 1;
    session.syncMasterChain();
    engine.limiter.lookahead_ms = 1;

    var source = [_]types.Sample{0} ** 1025;
    source[0] = 0.25;
    source[source.len - 1] = 0.5;
    engine.trackAt(0).pan = -1;
    engine.setTrackAudioRegions(0, &.{.{
        .start_frame = 0,
        .end_frame = source.len,
        .source_start_frame = 0,
        .source_length_frames = source.len,
        .source_sample_rate = 48_000,
        .channel_count = 1,
        .samples = &source,
    }});

    var out: [source.len * engine_mod.channels]types.Sample = undefined;
    _ = engine.send(.play);
    engine.renderRealtime(&out);
    try std.testing.expectEqual(672 * engine_mod.channels, std.mem.indexOfScalar(types.Sample, &out, 0.25).?);
    try render(&session, &out, 0);
    for (source, 0..) |sample, i| try std.testing.expectEqual(sample, out[i * engine_mod.channels]);
    try std.testing.expectEqual(source.len, engine.transport.position_frames);
    try std.testing.expect(engine.transport.playing);

    // Freeze taps the rack before the group, master effects and output limiter.
    try renderTrack(&session, 0, &out, .{ .start_frame = 0, .content_frames = source.len, .total_frames = source.len, .has_loop_region = false });
    for (source, 0..) |sample, i| try std.testing.expectEqual(sample, out[i * engine_mod.channels]);
}

test "a solo stem skips unrelated racks only during offline mixdown" {
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    const other = try session.addTrack("other");
    try session.setInstrument(other, .sampler);
    const engine = session.engine;
    // The free-running LFO records whether the rack processed this block.
    const pad = &session.racks.items[other].instrument.sampler.pad;
    pad.mod_dest = .gain;
    var block: [128 * engine_mod.channels]types.Sample = undefined;
    soloStem(&session, 0);
    engine.processOffline(null, &block);
    try std.testing.expectEqual(0, pad.mod_lfo.phase);

    engine.processTrack(other, &block);
    try std.testing.expect(pad.mod_lfo.phase > 0);
    pad.resetModulation();
    engine.process(&block);
    try std.testing.expect(pad.mod_lfo.phase > 0);
    pad.resetModulation();
    soloStem(&session, null);
    engine.processOffline(null, &block);
    try std.testing.expect(pad.mod_lfo.phase > 0);

    // An automated rack must still receive its parameter events.
    pad.resetModulation();
    engine.setTrackSynthParam(other, 0, 0, 0, &.{.{ .beat = 0, .value = 0.5 }});
    soloStem(&session, 0);
    engine.processOffline(null, &block);
    try std.testing.expect(pad.mod_lfo.phase > 0);
}

test "a solo stem matches the full graph with a drum pad detector and a latent parallel track" {
    const allocator = std.testing.allocator;
    var session = try Session.initDefaultWithSampleRate(allocator, 48_000);
    defer session.deinit();
    try session.setInstrument(0, .sampler);
    const rack = session.racks.items[0];
    const tone = try allocator.alloc(f32, 2048);
    @memset(tone, 0.125);
    rack.instrument.sampler.setSamples(tone, "tone");
    rack.pattern_player.?.addNote(.{ .pitch = 60, .start_beat = 0, .duration_beat = 1 });
    const key = try session.addTrack("key");
    try session.setInstrument(key, .drum_machine);
    const dm = &session.racks.items[key].instrument.drum_machine;
    const hit = try allocator.alloc(f32, 2048);
    @memset(hit, 0.75);
    dm.setPadSamples(0, hit, "kick");
    dm.toggleStep(0, 0);
    const comp = &(try rack.fx.insert(allocator, 0, .sidechain, 48_000)).payload.sidechain;
    comp.sidechain_source = .{ .track = key, .pad = 0 };
    comp.attack_ms = 0.1;
    comp.threshold_db = -30;
    session.syncTrackChain(0, rack);
    const other = try session.addTrack("parallel");
    try session.setInstrument(other, .audio);
    const parallel = session.racks.items[other];
    const fx = try parallel.fx.insert(allocator, 0, .limiter, 48_000);
    fx.payload.limiter.lookahead_ms = 10;
    session.syncTrackChain(other, parallel);

    var reference: [1025 * engine_mod.channels]types.Sample = undefined;
    var stem: @TypeOf(reference) = undefined;
    session.engine.trackAt(0).soloed = true;
    try render(&session, &reference, 0);
    soloStem(&session, 0);
    try render(&session, &stem, 0);
    try std.testing.expectEqualSlices(types.Sample, &reference, &stem);
    try std.testing.expect(std.mem.max(types.Sample, &stem) > 0.001);
    comp.sidechain_source = null;
    session.syncTrackChain(0, rack);
    try render(&session, &reference, 0);
    try std.testing.expect(reference[1024] > 2 * stem[1024]);
}

test "bounce aligns a soloed stem in a loop shorter than the other track's latency" {
    const allocator = std.testing.allocator;
    var session = try Session.initDefaultWithSampleRate(allocator, 48_000);
    defer session.deinit();
    const other = try session.addTrack("parallel");
    const rack = session.racks.items[other];
    const fx = try rack.fx.insert(allocator, 0, .limiter, 48_000);
    fx.payload.limiter.lookahead_ms = 10;
    session.syncTrackChain(other, rack);
    const engine = session.engine;
    engine.trackAt(0).pan = -1;
    engine.setTrackAudioRegions(0, &.{.{
        .start_frame = 11999,
        .end_frame = 12004,
        .source_start_frame = 0,
        .source_length_frames = 5,
        .source_sample_rate = 48_000,
        .channel_count = 1,
        .samples = &.{ 0.75, 0.25, 0, -0.5, 0.75 },
    }});
    _ = engine.send(.{ .set_loop = .{ .enabled = true, .start_frames = 12000, .end_frames = 12003 } });
    _ = engine.send(.{ .set_track_solo = .{ .track = 0, .soloed = true } });
    const selection = range(&session, 0.001);
    try std.testing.expectEqual(3, selection.content_frames);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/1-kick.wav", .{&tmp.sub_path});
    try writeFile(allocator, std.testing.io, path, &session, selection, .pcm24);
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, "1-kick.wav", allocator, .limited(1024));
    defer allocator.free(bytes);
    const decoded = try wav.parseInterleavedAlloc(allocator, bytes);
    defer allocator.free(decoded.samples);
    try std.testing.expectEqual(selection.total_frames * engine_mod.channels, decoded.samples.len);
    try std.testing.expectApproxEqAbs(0.25, decoded.samples[0], 1e-6);
    try std.testing.expectApproxEqAbs(-0.5, decoded.samples[4], 1e-6);
    try std.testing.expect(std.mem.allEqual(types.Sample, decoded.samples[6..], 0));
    try std.testing.expect(engine.transport.loop_enabled);
}

test "writeWav's decay tail stays silent instead of firing the loop's next repeat" {
    // Regression for a real user-reported bug: a 4-bar loop export was
    // audibly 5 bars, the 5th a repeat of the first. `PatternPlayer` fires
    // notes purely off transport position with no notion of "tail" meaning
    // decay-only - a tail_seconds long enough to reach the pattern's own
    // next repeat (here: exactly at content_frames, since the pattern's
    // loop length IS the content length) played a fresh note instead of
    // silence.
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    // Default length_beats (4) at the default 120bpm tempo: a short note
    // near the top of the loop, its 0.25s default release long finished
    // well before the loop's own next repeat 1.5s later.
    session.racks.items[0].pattern_player.?.addNote(
        .{ .pitch = 60, .start_beat = 0.0, .duration_beat = 0.5 },
    );

    const bounce_range = range(&session, 3.0); // tail well past one more loop repeat
    try std.testing.expectEqual(@as(u64, 96_000), bounce_range.content_frames); // 4 beats @ 120bpm, 48kHz

    const bytes = try std.testing.allocator.alloc(u8, bounce_range.total_frames * 4 + 256);
    defer std.testing.allocator.free(bytes);
    var writer = std.Io.Writer.fixed(bytes);
    try writeWav(&session, &writer, bounce_range, .pcm16);

    const parsed = try wav.parseAlloc(std.testing.allocator, writer.buffered());
    defer std.testing.allocator.free(parsed.samples);

    var onset_peak: f32 = 0.0;
    for (parsed.samples[0..12_000]) |s| onset_peak = @max(onset_peak, @abs(s));
    try std.testing.expect(onset_peak > 0.01); // the note actually sounded

    // Right where the loop's next repeat would have fired (frame
    // content_frames) - must be silent, not a fresh attack.
    var repeat_peak: f32 = 0.0;
    for (parsed.samples[bounce_range.content_frames..][0..2_000]) |s| repeat_peak = @max(repeat_peak, @abs(s));
    try std.testing.expectEqual(@as(f32, 0.0), repeat_peak);
}

test "writeWav stops at a content end that falls inside a block" {
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    // A range ending 86 frames into a 256-frame block, and one note just
    // past it but still inside that block. Nothing in the range sounds, so
    // the whole file, tail included, must be silent.
    const content_frames: u64 = 95_914;
    session.racks.items[0].pattern_player.?.addNote(
        .{ .pitch = 36, .start_beat = 3.998, .duration_beat = 0.25 },
    );
    session.engine.transport.loop_enabled = true;
    session.engine.transport.loop_start_frames = 0;
    session.engine.transport.loop_end_frames = content_frames;
    const bounce_range = range(&session, 1.0);
    try std.testing.expectEqual(content_frames, bounce_range.content_frames);
    try std.testing.expect(content_frames % types.default_block_frames != 0);

    const bytes = try std.testing.allocator.alloc(u8, bounce_range.total_frames * 4 + 256);
    defer std.testing.allocator.free(bytes);
    var writer = std.Io.Writer.fixed(bytes);
    try writeWav(&session, &writer, bounce_range, .pcm16);

    const parsed = try wav.parseAlloc(std.testing.allocator, writer.buffered());
    defer std.testing.allocator.free(parsed.samples);
    var peak: f32 = 0.0;
    for (parsed.samples) |sample| peak = @max(peak, @abs(sample));
    try std.testing.expectEqual(@as(f32, 0.0), peak);
}

test "encoded bounce round-trips through libsndfile with the same audio" {
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    session.racks.items[0].pattern_player.?.addNote(
        .{ .pitch = 60, .start_beat = 0.0, .duration_beat = 0.5 },
    );
    const bounce_range = range(&session, 0.0);

    var encoder: audio_file.Encoder = undefined;
    encoder.init(std.testing.allocator, .flac, 48_000, engine_mod.channels, 16) catch |err| switch (err) {
        // A libsndfile built without FLAC cannot be made to write one; the
        // WAV path is unaffected and still covered above.
        error.UnsupportedEncoding => return,
        else => |e| return e,
    };
    errdefer encoder.deinit(std.testing.allocator);
    try writeEncoded(&session, &encoder, bounce_range);
    const bytes = try encoder.finish(std.testing.allocator);
    defer std.testing.allocator.free(bytes);

    const decoded = try audio_file.parseInterleavedAlloc(std.testing.allocator, bytes);
    defer std.testing.allocator.free(decoded.samples);
    try std.testing.expectEqual(@as(u32, 48_000), decoded.sample_rate);
    try std.testing.expectEqual(engine_mod.channels, decoded.channel_count);
    try std.testing.expectEqual(bounce_range.total_frames * engine_mod.channels, decoded.samples.len);

    var peak: f32 = 0.0;
    for (decoded.samples) |s| peak = @max(peak, @abs(s));
    try std.testing.expect(peak > 0.01); // the note survived the encoder
}

test "the output extension picks the encoding" {
    try std.testing.expectEqual(audio_file.Encoding.flac, audio_file.Encoding.fromPath("mix.flac").?);
    try std.testing.expectEqual(audio_file.Encoding.flac, audio_file.Encoding.fromPath("MIX.FLAC").?);
    try std.testing.expectEqual(audio_file.Encoding.ogg_vorbis, audio_file.Encoding.fromPath("mix.ogg").?);
    try std.testing.expectEqual(@as(?audio_file.Encoding, null), audio_file.Encoding.fromPath("mix.wav"));
    try std.testing.expectEqual(@as(?audio_file.Encoding, null), audio_file.Encoding.fromPath("flac"));
}

test "contentBeats includes drum resolution and slicer length" {
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();

    try session.setInstrument(0, .drum_machine);
    session.racks.items[0].instrument.drum_machine.step_count = 12;
    session.racks.items[0].instrument.drum_machine.steps_per_beat = 3;
    try std.testing.expectEqual(@as(f64, 4.0), contentBeats(&session));

    try session.setInstrument(0, .slicer);
    session.racks.items[0].instrument.slicer.setStepCount(20);
    session.racks.items[0].instrument.slicer.steps_per_beat = 8;
    try std.testing.expectEqual(@as(f64, 2.5), contentBeats(&session));
}

test "range saturates overflowing render length" {
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    try std.testing.expectEqual(std.math.maxInt(u64), range(&session, std.math.inf(f32)).total_frames);

    try session.setInstrument(0, .poly_synth);
    session.racks.items[0].pattern_player.?.length_beats = std.math.floatMax(f64);
    try std.testing.expectEqual(std.math.maxInt(u64), range(&session, 0).total_frames);
}

test "stemName sanitizes paths and handles empty names" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1-bass_lead", stemName(&buf, "bass/lead", 0));
    try std.testing.expectEqualStrings("3-track", stemName(&buf, "", 2));
}

test "export preserves existing sibling files with a .tmp suffix" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    const selection: Range = .{ .start_frame = 0, .total_frames = 256, .content_frames = 256, .has_loop_region = false };
    for ([_][]const u8{ "mix.flac", "mix.wav" }) |name| {
        var buf: [256]u8 = undefined;
        const sibling = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/{s}.tmp", .{ &tmp.sub_path, name });
        const path = sibling[0 .. sibling.len - ".tmp".len];
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = sibling, .data = "another take" });
        writeFile(std.testing.allocator, std.testing.io, path, &session, selection, .pcm16) catch |err| switch (err) {
            error.UnsupportedEncoding => {},
            else => return err,
        };
        const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, sibling, std.testing.allocator, .limited(32));
        defer std.testing.allocator.free(data);
        try std.testing.expectEqualStrings("another take", data);
    }
}

test "failed export preserves destination and removes temporary file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bounce.wav", .{&tmp.sub_path});
    var tmp_path_buf: [260]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, "{s}.tmp", .{path});
    {
        const file = try std.Io.Dir.cwd().createFile(std.testing.io, path, .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "existing");
    }

    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    const too_large: Range = .{ .start_frame = 0, .total_frames = std.math.maxInt(u32), .has_loop_region = false, .content_frames = std.math.maxInt(u32) };
    try std.testing.expectError(error.FileTooLarge, writeFile(std.testing.allocator, std.testing.io, path, &session, too_large, .pcm16));

    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(16));
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("existing", data);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, tmp_path, .{}));
}

test "export refuses to overwrite a project file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/song.wsj", .{&tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = &project_magic });

    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    try std.testing.expectError(error.RefusingToOverwriteProject, writeFile(
        std.testing.allocator,
        std.testing.io,
        path,
        &session,
        range(&session, 0),
        .pcm16,
    ));

    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(project_magic.len + 1));
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualSlices(u8, &project_magic, data);
}

test "offline render honors its range with a stop and seek queued before export" {
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    session.racks.items[0].pattern_player.?.addNote(.{ .pitch = 60, .start_beat = 1, .duration_beat = 0.5 });
    const engine = session.engine;
    _ = engine.send(.stop);
    _ = engine.send(.{ .seek_frames = 1234 });
    var buffer: [256 * engine_mod.channels]types.Sample = undefined;
    try render(&session, &buffer, 24_000);
    try std.testing.expect(!std.mem.allEqual(types.Sample, &buffer, 0));
    try std.testing.expectEqual(1234, engine.transport.position_frames);
    try std.testing.expect(!engine.transport.playing);
}

test "rendering the same session twice gives the same audio" {
    // What makes stems sum back to the mix: `render-stems` renders each
    // track through this path in turn, so anything a render leaves behind
    // shows up in the next one. It cost a real bug - the synth's per-trigger
    // PRNG picks every voice's oscillator start phases and survived the
    // reset, so every stem after the first came out phase-shifted against
    // the mix it belonged to.
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    session.racks.items[0].pattern_player.?.addNote(.{ .pitch = 60, .start_beat = 0.0, .duration_beat = 0.5 });
    session.racks.items[0].pattern_player.?.addNote(.{ .pitch = 67, .start_beat = 1.0, .duration_beat = 0.5 });

    const bounce_range = range(&session, 1.0);
    const count: usize = @intCast(bounce_range.total_frames * engine_mod.channels);
    const first = try std.testing.allocator.alloc(types.Sample, count);
    defer std.testing.allocator.free(first);
    const second = try std.testing.allocator.alloc(types.Sample, count);
    defer std.testing.allocator.free(second);

    // A reverb still ringing on a bus leaks into the next render just as
    // audibly as one on a track.
    _ = try session.master_fx.insert(std.testing.allocator, 0, .reverb, 48_000);
    session.syncMasterChain();
    const group = try session.addGroup("bus");
    _ = try session.groups[group].?.fx.insert(std.testing.allocator, 0, .reverb, 48_000);
    session.assignTrackGroup(0, group);
    session.syncGroupChain(group);

    try render(&session, first, bounce_range.start_frame);
    try render(&session, second, bounce_range.start_frame);

    var peak: f32 = 0.0;
    for (first) |s| peak = @max(peak, @abs(s));
    try std.testing.expect(peak > 0.01); // the notes actually sounded
    try std.testing.expectEqualSlices(types.Sample, first, second);
}

fn checkPadBounce(kind: @import("rack.zig").InstrumentKind) !void {
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    try session.setInstrument(0, kind);
    const rack = session.racks.items[0];
    const samples = try std.testing.allocator.alloc(f32, 2400);
    @memset(samples, 0.25);
    const pad = switch (rack.instrument) {
        .sampler => |*s| blk: {
            s.setSamples(samples, "tone");
            rack.pattern_player.?.addNote(.{ .pitch = s.root_note, .start_beat = 0, .duration_beat = 1 });
            break :blk &s.pad;
        },
        .drum_machine => |*dm| blk: {
            dm.setPadSamples(0, samples, "hit");
            dm.toggleStep(0, 0);
            break :blk &dm.pads[0].?.pad;
        },
        .slicer => |*sl| blk: {
            sl.setSamples(samples, "chop");
            sl.toggleStep(0, 0);
            break :blk &sl.slices[0];
        },
        else => unreachable,
    };
    pad.mod_dest = .gain;
    pad.mod_rate_hz = 7.5;
    pad.mod_depth = 0.8;
    pad.mod_lfo.phase = 0.25;
    pad.mod_frames = 13;
    rack.instrument.device().?.sendEvent(.all_off);
    try std.testing.expectEqual(0.25, pad.mod_lfo.phase);
    try std.testing.expectEqual(13, pad.mod_frames);

    // End partway through a modulation interval to exercise both clocks.
    var first: [1201 * engine_mod.channels]types.Sample = undefined;
    var second: @TypeOf(first) = undefined;
    try render(&session, &first, 0);
    try render(&session, &second, 0);
    try std.testing.expect(std.mem.max(types.Sample, &first) > 0.01);
    try std.testing.expectEqualSlices(types.Sample, &first, &second);
}

test "bounce restarts sampler modulation" {
    try checkPadBounce(.sampler);
}

test "bounce restarts drum pad modulation" {
    try checkPadBounce(.drum_machine);
}

test "bounce restarts slice modulation" {
    try checkPadBounce(.slicer);
}

test "offline render excludes the click, preview, monitored input and live MIDI" {
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    try session.setInstrument(0, .poly_synth);
    const engine = session.engine;
    const clip = try std.testing.allocator.alloc(f32, 4_800);
    @memset(clip, 0.125);
    engine.preview.setSamples(clip, "audition");
    session.setMetronome(true);
    _ = engine.send(.preview_play);
    engine.monitorInput(&.{0.25});
    _ = engine.sendMidi(.{ .note_on = .{ .track = 0, .note = 60, .velocity = 1 } });
    engine.setResampleSource(.master);

    var buffer: [256 * engine_mod.channels]types.Sample = undefined;
    try render(&session, &buffer, 0);
    try std.testing.expect(std.mem.allEqual(types.Sample, &buffer, 0));
    try std.testing.expect(engine.popResample() == null);
    try std.testing.expect(engine.metronome_enabled);
    engine.process(&buffer);
    try std.testing.expect(buffer[0] >= 0.25);
    try std.testing.expect(engine.track_peak[0][0] > 0);
    try std.testing.expect(engine.popResample() != null);
}

test "offline render leaves an armed count-in and live playhead untouched" {
    var session = try Session.initDefaultWithSampleRate(std.testing.allocator, 48_000);
    defer session.deinit();
    const engine = session.engine;
    _ = engine.send(.{ .seek_frames = 321 });
    _ = engine.send(.{ .record = 1 });
    var buffer: [256 * engine_mod.channels]types.Sample = undefined;
    engine.process(&buffer);
    const remaining = engine.pre_roll_frames_remaining;
    try std.testing.expect(remaining > 0);
    try render(&session, &buffer, 0);
    try std.testing.expectEqual(remaining, engine.pre_roll_frames_remaining);
    try std.testing.expectEqual(321, engine.uiSnapshot().position_frames);
    try std.testing.expect(std.mem.allEqual(types.Sample, &buffer, 0));
}

test "FX automation at the bounce start determines how many frames to discard" {
    const allocator = std.testing.allocator;
    var session = try Session.initDefaultWithSampleRate(allocator, 48_000);
    defer session.deinit();
    const engine = session.engine;
    const rack = session.racks.items[0];
    const unit = try rack.fx.insert(allocator, 0, .limiter, 48_000);
    session.syncTrackChain(0, rack);
    const start = engine.transport.framesAtBeats(1);
    var source = [_]types.Sample{0} ** 128;
    source[0] = 0.25;
    source[source.len - 1] = 0.5;
    engine.trackAt(0).pan = -1;
    engine.setTrackAudioRegions(0, &.{.{
        .start_frame = start,
        .end_frame = start + source.len,
        .source_start_frame = 0,
        .source_length_frames = source.len,
        .source_sample_rate = 48_000,
        .channel_count = 1,
        .samples = &source,
    }});
    engine.setTrackSynthParam(0, 0, unit.instance_id, 2, &.{
        .{ .beat = 0, .value = 0 },
        .{ .beat = 1, .value = 1 },
    });
    var out: [source.len * engine_mod.channels]types.Sample = undefined;
    try render(&session, &out, start);
    for (source, 0..) |sample, i| try std.testing.expectEqual(sample, out[i * engine_mod.channels]);
    unit.payload.limiter.lookahead_ms = 0;
    try renderTrack(&session, 0, &out, .{ .start_frame = start, .content_frames = source.len, .total_frames = source.len, .has_loop_region = false });
    for (source, 0..) |sample, i| try std.testing.expectEqual(sample, out[i * engine_mod.channels]);
}
