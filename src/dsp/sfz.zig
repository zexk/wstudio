//! Bounded SFZ reader. It resolves SFZ global/group/region inheritance and
//! external samples into the same flat sample bank used by SF2 playback.
//! Unsupported performance features fail or collapse explicitly instead of
//! claiming full SFZ compatibility.

const std = @import("std");
const audio_file = @import("../core/audio_file.zig");
const sample_bank = @import("soundfont.zig");

const Region = sample_bank.Region;
const Preset = sample_bank.Preset;
const SampleBank = sample_bank.SampleBank;

pub const ParseError = error{
    Empty,
    Malformed,
    MissingSample,
    UnsupportedOpcode,
    InvalidValue,
    InvalidPath,
    SampleTooLarge,
    OutputTooLarge,
};

// Match the SF2 attenuation floor. Quiet bundled takes need over 60 dB
// of compensation, including the global trim.
const min_volume_db = -144;
const max_volume_db = 72;

const Settings = struct {
    sample: ?[]const u8 = null,
    trigger_release: bool = false,
    key_lo: u8 = 0,
    key_hi: u8 = 127,
    vel_lo: u8 = 0,
    vel_hi: u8 = 127,
    velocity: Region.Velocity = .{},
    root_key: u8 = 60,
    scale_tuning_cents: f32 = 100,
    tune_cents: f32 = 0,
    /// `volume` replaces the scope above it; `global_volume` is a separate
    /// figure that adds on top of whatever `volume` ends up being. Two fields
    /// rather than one running total, which made a region's `volume` stack
    /// with its global's instead of replacing it.
    volume_db: f32 = 0,
    global_volume_db: f32 = 0,
    offset: u32 = 0,
    attack_s: f32 = 0,
    decay_s: f32 = 0,
    sustain: f32 = 1,
    release_s: f32 = 0.1,
    seq_position: u16 = 1,
    seq_length: u16 = 1,
    loops: bool = false,
    loop_start: u32 = 0,
    loop_end: u32 = 0,
    cc64_lo: u8 = 0,
    cc64_hi: u8 = 127,
};

pub fn parse(
    allocator: std.mem.Allocator,
    io: std.Io,
    sample_dir: std.Io.Dir,
    text: []const u8,
    name: []const u8,
    target_sample_rate: u32,
) !SampleBank {
    if (target_sample_rate == 0) return error.InvalidValue;
    var samples: std.ArrayListUnmanaged(f32) = .empty;
    errdefer samples.deinit(allocator);
    var regions: std.ArrayListUnmanaged(Region) = .empty;
    errdefer regions.deinit(allocator);

    var global: Settings = .{};
    var group = global;
    var current: ?Settings = null;
    var in_group = false;
    var section: enum { none, global, group, region } = .none;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const before_comment = if (std.mem.indexOf(u8, raw_line, "//")) |i| raw_line[0..i] else raw_line;
        // A line is a token stream, not one opcode: SFZ packs several
        // `key=value` pairs per line and writes headers inline before them.
        var rest = std.mem.trim(u8, before_comment, " \t\r");
        while (rest.len > 0) {
            if (rest[0] == '<') {
                const close = std.mem.indexOfScalar(u8, rest, '>') orelse return error.Malformed;
                if (current) |r| try appendRegion(allocator, io, sample_dir, target_sample_rate, r, &samples, &regions);
                current = null;
                const header = rest[0 .. close + 1];
                if (std.mem.eql(u8, header, "<global>")) {
                    section = .global;
                    global = .{};
                    in_group = false;
                } else if (std.mem.eql(u8, header, "<group>")) {
                    section = .group;
                    group = global;
                    in_group = true;
                } else if (std.mem.eql(u8, header, "<region>")) {
                    section = .region;
                    // `group` is a snapshot taken when its header was read, so
                    // it only carries the `<global>` opcodes seen by then. A
                    // file that writes regions straight under `<global>` has to
                    // inherit from `global` itself or it loses all of them.
                    current = if (in_group) group else global;
                } else return error.UnsupportedOpcode;
                rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
                continue;
            }
            const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return error.Malformed;
            const key = std.mem.trim(u8, rest[0..eq], " \t");
            const after = rest[eq + 1 ..];
            const end = valueEnd(after);
            const value = std.mem.trim(u8, after[0..end], " \t");
            if (key.len == 0 or value.len == 0) return error.Malformed;
            switch (section) {
                .global => try apply(&global, key, value),
                .group => try apply(&group, key, value),
                .region => try apply(&(current orelse return error.Malformed), key, value),
                .none => return error.Malformed,
            }
            rest = std.mem.trimStart(u8, after[end..], " \t");
        }
    }
    if (current) |r| try appendRegion(allocator, io, sample_dir, target_sample_rate, r, &samples, &regions);
    if (regions.items.len == 0) return error.Empty;

    var fixed_name = [_]u8{0} ** 20;
    @memcpy(fixed_name[0..@min(name.len, fixed_name.len)], name[0..@min(name.len, fixed_name.len)]);
    const owned_regions = try regions.toOwnedSlice(allocator);
    errdefer allocator.free(owned_regions);
    const owned_samples = try samples.toOwnedSlice(allocator);
    errdefer allocator.free(owned_samples);
    const presets = try allocator.alloc(Preset, 1);
    errdefer allocator.free(presets);
    presets[0] = .{ .name = fixed_name, .bank = 0, .program = 0, .regions = owned_regions };
    return .{ .allocator = allocator, .sample_data = owned_samples, .presets = presets };
}

fn apply(s: *Settings, key: []const u8, value: []const u8) ParseError!void {
    if (std.mem.eql(u8, key, "sample")) s.sample = value else if (std.mem.eql(u8, key, "trigger")) {
        if (std.mem.eql(u8, value, "attack")) s.trigger_release = false else if (std.mem.eql(u8, value, "release")) s.trigger_release = true else return error.UnsupportedOpcode;
    } else if (std.mem.eql(u8, key, "loop_mode")) {
        // `loop_sustain` collapses to a plain loop for the same reason SF2
        // sample mode 3 does (see soundfont.zig): the unlooped tail after
        // key-up is the part we drop.
        if (std.mem.eql(u8, value, "no_loop") or std.mem.eql(u8, value, "one_shot")) s.loops = false else if (std.mem.eql(u8, value, "loop_continuous") or std.mem.eql(u8, value, "loop_sustain")) s.loops = true else return error.UnsupportedOpcode;
    } else if (std.mem.eql(u8, key, "key")) {
        const v = try midi(value);
        s.key_lo = v;
        s.key_hi = v;
        s.root_key = v;
    } else if (std.mem.eql(u8, key, "xfin_lovel")) {
        s.velocity.in_lo = try midi(value);
    } else if (std.mem.eql(u8, key, "xfin_hivel")) {
        s.velocity.in_hi = try midi(value);
    } else if (std.mem.eql(u8, key, "xfout_lovel")) {
        s.velocity.out_lo = try midi(value);
    } else if (std.mem.eql(u8, key, "xfout_hivel")) {
        s.velocity.out_hi = try midi(value);
    } else if (std.mem.eql(u8, key, "lokey")) {
        s.key_lo = try midi(value);
    } else if (std.mem.eql(u8, key, "hikey")) {
        s.key_hi = try midi(value);
    } else if (std.mem.eql(u8, key, "lovel")) {
        s.vel_lo = try midi(value);
    } else if (std.mem.eql(u8, key, "hivel")) {
        s.vel_hi = try midi(value);
    } else if (std.mem.eql(u8, key, "pitch_keycenter")) {
        s.root_key = try midi(value);
    } else if (std.mem.eql(u8, key, "pitch_keytrack")) {
        s.scale_tuning_cents = try boundedFloat(value, -1200, 1200);
    } else if (std.mem.eql(u8, key, "tune")) {
        s.tune_cents = try boundedFloat(value, -12_000, 12_000);
    } else if (std.mem.eql(u8, key, "volume")) {
        s.volume_db = try boundedFloat(value, min_volume_db, max_volume_db);
    } else if (std.mem.eql(u8, key, "global_volume")) {
        s.global_volume_db = try boundedFloat(value, min_volume_db, max_volume_db);
    } else if (std.mem.eql(u8, key, "offset")) {
        s.offset = try uint(u32, value);
    } else if (std.mem.eql(u8, key, "loop_start")) {
        s.loop_start = try uint(u32, value);
    } else if (std.mem.eql(u8, key, "loop_end")) {
        s.loop_end = try uint(u32, value);
    } else if (std.mem.eql(u8, key, "ampeg_attack")) {
        s.attack_s = try boundedFloat(value, 0, 100);
    } else if (std.mem.eql(u8, key, "ampeg_decay")) {
        s.decay_s = try boundedFloat(value, 0, 100);
    } else if (std.mem.eql(u8, key, "ampeg_sustain")) {
        s.sustain = std.math.clamp((try float(value)) / 100, 0, 1);
    } else if (std.mem.eql(u8, key, "ampeg_release")) {
        s.release_s = try boundedFloat(value, 0, 100);
    } else if (std.mem.eql(u8, key, "seq_position")) {
        s.seq_position = try uint(u16, value);
    } else if (std.mem.eql(u8, key, "seq_length")) {
        s.seq_length = try uint(u16, value);
    } else if (std.mem.eql(u8, key, "amp_veltrack")) {
        s.velocity.tracking = std.math.clamp(try float(value), 0, 100) / 100;
    } else if (std.mem.eql(u8, key, "rt_decay")) {
        _ = try float(value);
    } else if (std.mem.eql(u8, key, "ampeg_dynamic") or std.mem.eql(u8, key, "group_label")) {
        // Editor metadata and an envelope-recalculation hint: neither changes
        // a rendered sample, and rejecting them would lock out every VSCO 2
        // patch, which sets both.
    } else if (std.mem.eql(u8, key, "locc64") or std.mem.eql(u8, key, "on_locc64")) s.cc64_lo = try midi(value) else if (std.mem.eql(u8, key, "hicc64") or std.mem.eql(u8, key, "on_hicc64")) s.cc64_hi = try midi(value) else return error.UnsupportedOpcode;
}

fn appendRegion(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, sample_rate: u32, s: Settings, samples: *std.ArrayListUnmanaged(f32), regions: *std.ArrayListUnmanaged(Region)) !void {
    if (s.trigger_release or s.cc64_lo > 0) return;
    if (s.key_lo > s.key_hi or s.vel_lo > s.vel_hi) return;
    const volume_db = s.volume_db + s.global_volume_db;
    if (volume_db < min_volume_db or volume_db > max_volume_db) return error.InvalidValue;
    // A member numbered past its own sequence length can never come up in the
    // player's `counter % seq_length` rotation, so it would be a silent
    // region taking up pool space.
    if (s.seq_length > std.math.maxInt(u8) or s.seq_position == 0 or s.seq_position > s.seq_length) return;
    const path = s.sample orelse return error.MissingSample;
    if (std.fs.path.isAbsolute(path) or std.mem.indexOf(u8, path, "..") != null) return error.InvalidPath;
    const bytes = try dir.readFileAlloc(io, path, allocator, .limited(256 * 1024 * 1024));
    defer allocator.free(bytes);
    // Whatever libsndfile makes of the bytes, rather than a branch per
    // extension: an SFZ pack can point at any of the formats it reads.
    const raw = try audio_file.parseMonoOrStereoAlloc(allocator, bytes);
    defer allocator.free(raw.samples);
    if (raw.sample_rate == 0) return error.InvalidValue;
    const frames = raw.samples.len / raw.channel_count;
    if (s.offset >= frames) return;
    const offset: usize = s.offset;
    // Kept at its recorded rate: the voice already reads the pool at an
    // arbitrary pitch ratio, so a 44.1k sample in a 48k project is one more
    // constant folded into that ratio. Band-limiting all of it up front
    // instead cost 31 of the grand piano's 33 second load.
    const decoded = raw.samples[offset * raw.channel_count ..];
    const start = samples.items.len;
    if (decoded.len > std.math.maxInt(u32) - start) return error.OutputTooLarge;
    const count = frames - offset;
    const end = start + count;
    if (raw.channel_count == 2) {
        const planes = try samples.addManyAsSlice(allocator, decoded.len);
        for (0..count) |i| {
            planes[i] = decoded[2 * i];
            planes[count + i] = decoded[2 * i + 1];
        }
    } else try samples.appendSlice(allocator, decoded);
    // SFZ counts loop points in source frames from the file start and calls
    // the last looped frame `loop_end`; the pool wants pool indices and an
    // exclusive end. A loop that `offset` already cut past, or one the file
    // is too short for, degrades to no loop rather than reading a neighbour.
    const loops = s.loops and s.loop_end > s.loop_start and
        s.loop_start >= offset and s.loop_end < frames;
    try regions.append(allocator, .{
        .start = @intCast(start),
        .end = @intCast(end),
        .stereo = raw.channel_count == 2,
        .loop_start = @intCast(if (loops) start + (s.loop_start - offset) else end),
        .loop_end = @intCast(if (loops) start + (s.loop_end - offset) + 1 else end),
        .loops = loops,
        .key_lo = s.key_lo,
        .key_hi = s.key_hi,
        .vel_lo = s.vel_lo,
        .vel_hi = s.vel_hi,
        .velocity = s.velocity,
        .root_key = s.root_key,
        .scale_tuning_cents = s.scale_tuning_cents,
        .tune_semitones = @as(f64, s.tune_cents) / 100,
        .rate_ratio = @as(f64, @floatFromInt(raw.sample_rate)) / @as(f64, @floatFromInt(sample_rate)),
        .pan = 0,
        .attenuation_gain = std.math.pow(f32, 10, volume_db / 20),
        .delay_s = 0,
        .attack_s = s.attack_s,
        .hold_s = 0,
        .decay_s = s.decay_s,
        .sustain = s.sustain,
        .release_s = s.release_s,
        .filter_cutoff_hz = null,
        .filter_q = 1,
        .exclusive_class = 0,
        .seq_position = @intCast(s.seq_position),
        .seq_length = @intCast(s.seq_length),
    });
}

/// Where an opcode's value ends inside `after` (the text past its `=`). A
/// sample path may contain spaces, so stop at a header or the next opcode.
fn valueEnd(after: []const u8) usize {
    for (after, 0..) |ch, pos| {
        if (ch == '<' and (pos == 0 or std.ascii.isWhitespace(after[pos - 1]))) return pos;
        if (ch != '=') continue;
        var i = pos;
        while (i > 0 and std.ascii.isWhitespace(after[i - 1])) i -= 1;
        while (i > 0 and !std.ascii.isWhitespace(after[i - 1])) i -= 1;
        // No whitespace ahead of it: that `=` sits inside this value.
        if (i > 0) return i;
    }
    return after.len;
}

fn uint(comptime T: type, value: []const u8) ParseError!T {
    return std.fmt.parseInt(T, value, 10) catch error.InvalidValue;
}
fn float(value: []const u8) ParseError!f32 {
    const v = std.fmt.parseFloat(f32, value) catch return error.InvalidValue;
    return if (std.math.isFinite(v)) v else error.InvalidValue;
}
fn boundedFloat(value: []const u8, min: f32, max: f32) ParseError!f32 {
    const v = try float(value);
    return if (v >= min and v <= max) v else error.InvalidValue;
}
fn midi(value: []const u8) ParseError!u8 {
    const v = try uint(u8, value);
    return if (v <= 127) v else error.InvalidValue;
}

fn writeTestSample(dir: std.Io.Dir) !void {
    var wav_buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&wav_buf);
    try @import("../core/wav.zig").write(&writer, 48_000, 1, &.{ 0.25, -0.25 }, .pcm16);
    try dir.writeFile(std.testing.io, .{ .sub_path = "tone.wav", .data = writer.buffered() });
}

fn expectRejected(dir: std.Io.Dir, text: []const u8, rate: u32, expected: ParseError) !void {
    var bank = parse(std.testing.allocator, std.testing.io, dir, text, "Test", rate) catch |err|
        return std.testing.expectEqual(@as(anyerror, expected), err);
    defer bank.deinit();
    return error.ExpectedParseFailure;
}

test "SFZ rejects unplayable pitch ratios in looped regions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSample(tmp.dir);
    inline for (.{ "pitch_keytrack", "tune" }) |key| {
        inline for (.{ "1e38", "-1e38" }) |value| {
            try expectRejected(tmp.dir, "<region> sample=tone.wav loop_mode=loop_continuous loop_end=1 " ++ key ++ "=" ++ value, 48_000, error.InvalidValue);
        }
    }
}

test "SFZ rejects a zero target rate before building playback ratios" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSample(tmp.dir);
    try expectRejected(tmp.dir, "<region> sample=tone.wav", 0, error.InvalidValue);
}

test "SFZ pitch limits keep looped voices finite on the outermost keys" {
    const Player = @import("soundfont_player.zig").SoundfontPlayer;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSample(tmp.dir);
    for ([_][]const u8{ "tune=12000 pitch_keytrack=1200", "tune=-12000 pitch_keytrack=-1200" }) |pitch| {
        var buf: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "<region> sample=tone.wav loop_mode=loop_continuous loop_end=1 {s}", .{pitch});
        var p = Player.init(std.testing.allocator, 48_000);
        defer p.deinit();
        p.font = try parse(p.allocator, std.testing.io, tmp.dir, text, "Test", p.sample_rate);
        p.trigger(0, 1, 0);
        p.trigger(127, 1, 0);
        var out = [_]f32{0} ** 128;
        p.processBlock(&out);
        for (out) |sample| try std.testing.expect(std.math.isFinite(sample));
        for (p.voices[0..2]) |v| try std.testing.expect(v.active and v.playback_rate > 0 and std.math.isFinite(v.playback_rate));
    }
}

test "SFZ rejects envelope times that would park a voice indefinitely" {
    var settings: Settings = .{};
    inline for (.{ "ampeg_attack", "ampeg_decay", "ampeg_release" }) |key| {
        try std.testing.expectError(error.InvalidValue, apply(&settings, key, "1e38"));
        try std.testing.expectError(error.InvalidValue, apply(&settings, key, "-1"));
        try apply(&settings, key, "0");
        try apply(&settings, key, "100");
    }
    try apply(&settings, "ampeg_sustain", "1e38");
    try apply(&settings, "amp_veltrack", "-1e38");
    try std.testing.expectEqual(1, settings.sustain);
    try std.testing.expectEqual(0, settings.velocity.tracking);
}

test "SFZ rejects excessive volume before converting decibels to gain" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSample(tmp.dir);
    inline for (.{ "volume", "global_volume" }) |key| {
        inline for (.{ "1e38", "-1e38", "1e400", "nan", "inf" }) |value| {
            try expectRejected(tmp.dir, "<region> sample=tone.wav " ++ key ++ "=" ++ value, 48_000, error.InvalidValue);
        }
    }
}

test "SFZ bounds total volume after global and local inheritance" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSample(tmp.dir);
    try expectRejected(tmp.dir, "<global> global_volume=60\n<region> sample=tone.wav volume=60", 48_000, error.InvalidValue);
    var bank = try parse(std.testing.allocator, std.testing.io, tmp.dir, "<global> global_volume=2\n<region> sample=tone.wav volume=63", "Quiet take", 48_000);
    defer bank.deinit();
    try std.testing.expectApproxEqRel(std.math.pow(f32, 10, 65.0 / 20.0), bank.presets[0].regions[0].attenuation_gain, 1e-5);
}

test "SFZ global and group inheritance resolve into shared sample bank" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wav_buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&wav_buf);
    try @import("../core/wav.zig").write(&writer, 48_000, 1, &.{ 0.25, -0.25 }, .pcm16);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tone.wav", .data = writer.buffered() });
    const bank = try parse(std.testing.allocator, std.testing.io, tmp.dir, "<global>\nvolume=-6\n<group>\nampeg_release=0.4\n<region>\nsample=tone.wav\nlokey=60\nhikey=62\npitch_keycenter=61\nlovel=1\nhivel=80\n", "Piano", 48_000);
    var owned = bank;
    defer owned.deinit();
    try std.testing.expectEqual(@as(usize, 1), owned.presets.len);
    try std.testing.expectEqual(@as(usize, 1), owned.presets[0].regions.len);
    const r = owned.presets[0].regions[0];
    try std.testing.expectEqual(@as(u8, 60), r.key_lo);
    try std.testing.expectEqual(@as(u8, 80), r.vel_hi);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), r.release_s, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.501187), r.attenuation_gain, 1e-5);
}

test "off-rate sample keeps its recorded frames and native rate ratio" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wav_buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&wav_buf);
    const frames = [_]f32{ 0, 0.5, 1, 0.5, 0, -0.5, -1, -0.5 };
    try @import("../core/wav.zig").write(&writer, 44_100, 1, &frames, .pcm16);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tone.wav", .data = writer.buffered() });
    var bank = try parse(std.testing.allocator, std.testing.io, tmp.dir, "<region>\nsample=tone.wav\ntune=0\n", "Piano", 48_000);
    defer bank.deinit();
    // No resampling at load: the pool holds the file's own frames.
    try std.testing.expectEqual(frames.len, bank.sample_data.len);
    const r = bank.presets[0].regions[0];
    const rate = r.rate_ratio * std.math.pow(f64, 2.0, r.tune_semitones / 12.0);
    try std.testing.expectApproxEqAbs(@as(f64, 44_100), rate * 48_000, 1e-8);
}

test "SFZ missing values cannot absorb the next region or its sample" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSample(tmp.dir);
    for ([_][]const u8{
        "<region> sample= <region> sample=tone.wav",
        "<region> sample=<region> sample=tone.wav",
        "<region> sample=tone.wav tune= <region> sample=tone.wav",
        "<region> sample=tone.wav tune= key=60",
        "<region> sample=tone.wav tune= // no value",
        "<group> group_label= <region> sample=tone.wav",
    }) |text| try expectRejected(tmp.dir, text, 48_000, error.Malformed);
    try expectRejected(tmp.dir, "<region> key=60 <region> sample=tone.wav", 48_000, error.MissingSample);
}

test "SFZ keeps adjacent regions on one line and accepts spaces around equals" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSample(tmp.dir);
    const text = "<global> volume = -3 <group> ampeg_decay=0.25 <region> key=60 sample=tone.wav <region> sample = tone.wav key = 61";
    var bank = try parse(std.testing.allocator, std.testing.io, tmp.dir, text, "Pair", 48_000);
    defer bank.deinit();
    const regions = bank.presets[0].regions;
    try std.testing.expectEqual(2, regions.len);
    try std.testing.expectEqual(60, regions[0].root_key);
    try std.testing.expectEqual(61, regions[1].root_key);
    for (regions) |r| try std.testing.expectEqual(0.25, r.decay_s);
}

test "SFZ reads inline headers and several opcodes per line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wav_buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&wav_buf);
    try @import("../core/wav.zig").write(&writer, 48_000, 1, &.{ 0.25, -0.25 }, .pcm16);
    // A space in the file name: the value must not stop at the first space.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "grand tone.wav", .data = writer.buffered() });
    var bank = try parse(std.testing.allocator, std.testing.io, tmp.dir, "<group> ampeg_release=0.4\n<region> sample=grand tone.wav lokey=60 hikey=62 pitch_keycenter=61 // tail\n", "Piano", 48_000);
    defer bank.deinit();
    try std.testing.expectEqual(@as(usize, 1), bank.presets[0].regions.len);
    const r = bank.presets[0].regions[0];
    try std.testing.expectEqual(@as(u8, 60), r.key_lo);
    try std.testing.expectEqual(@as(u8, 62), r.key_hi);
    try std.testing.expectEqual(@as(u8, 61), r.root_key);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), r.release_s, 1e-6);
}

test "SFZ drops regions with no playable frames, keys or velocities" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSample(tmp.dir);
    const text =
        \\<region> sample=tone.wav offset=2
        \\<region> sample=tone.wav offset=4294967295
        \\<region> sample=tone.wav lokey=64 hikey=63
        \\<region> sample=tone.wav lovel=100 hivel=80
        \\<region> sample=tone.wav offset=1 loop_mode=loop_continuous loop_start=1 loop_end=4294967295
    ;
    var bank = try parse(std.testing.allocator, std.testing.io, tmp.dir, text, "Trim", 48_000);
    defer bank.deinit();
    try std.testing.expectEqual(1, bank.presets[0].regions.len);
    try std.testing.expectEqual(1, bank.sample_data.len);
    try std.testing.expect(!bank.presets[0].regions[0].loops);
    try expectRejected(tmp.dir, "<region> sample=tone.wav offset=4294967295", 48_000, error.Empty);
    try expectRejected(tmp.dir, "<region> sample=tone.wav offset=4294967296", 48_000, error.InvalidValue);
}

test "SFZ loop points land in the pool, offset and all" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wav_buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&wav_buf);
    const frames = [_]f32{ 0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7 };
    try @import("../core/wav.zig").write(&writer, 48_000, 1, &frames, .pcm16);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tone.wav", .data = writer.buffered() });

    // Two regions so the second one starts at a non-zero pool offset, which is
    // where a file-relative loop point would otherwise be read as a pool one.
    const text =
        \\<global> loop_mode=loop_continuous
        \\<region> sample=tone.wav loop_start=2 loop_end=5
        \\<region> sample=tone.wav offset=1 loop_start=2 loop_end=5
        \\
    ;
    var bank = try parse(std.testing.allocator, std.testing.io, tmp.dir, text, "Loop", 48_000);
    defer bank.deinit();
    const regions = bank.presets[0].regions;
    try std.testing.expectEqual(@as(usize, 2), regions.len);
    // `loop_end` is SFZ's last looped frame; the pool wants one past it.
    try std.testing.expect(regions[0].loops);
    try std.testing.expectEqual(@as(u32, 2), regions[0].loop_start);
    try std.testing.expectEqual(@as(u32, 6), regions[0].loop_end);
    // Second region: pool starts at 8, and `offset=1` shifts the loop back one.
    try std.testing.expect(regions[1].loops);
    try std.testing.expectEqual(@as(u32, 9), regions[1].loop_start);
    try std.testing.expectEqual(@as(u32, 13), regions[1].loop_end);

    // no_loop wins even with loop points present, and an out-of-range loop
    // degrades to no loop rather than reading the neighbouring region.
    var plain = try parse(std.testing.allocator, std.testing.io, tmp.dir, "<region> sample=tone.wav loop_mode=no_loop loop_start=2 loop_end=5\n", "Loop", 48_000);
    defer plain.deinit();
    try std.testing.expect(!plain.presets[0].regions[0].loops);
    var past = try parse(std.testing.allocator, std.testing.io, tmp.dir, "<region> sample=tone.wav loop_mode=loop_continuous loop_start=2 loop_end=99\n", "Loop", 48_000);
    defer past.deinit();
    try std.testing.expect(!past.presets[0].regions[0].loops);
}

test "SFZ rejects MIDI-domain values above 127" {
    inline for ([_][]const u8{ "key", "lokey", "hikey", "pitch_keycenter", "lovel", "hivel", "xfin_lovel", "xfin_hivel", "xfout_lovel", "xfout_hivel", "locc64", "hicc64", "on_locc64", "on_hicc64" }) |opcode| {
        var settings: Settings = .{};
        try std.testing.expectError(error.InvalidValue, apply(&settings, opcode, "128"));
    }
}

fn parseForAllocationTest(allocator: std.mem.Allocator, dir: std.Io.Dir) !void {
    var bank = try parse(allocator, std.testing.io, dir, "<region>\nsample=tone.wav\n", "Piano", 48_000);
    bank.deinit();
}

test "SFZ parse cleans partial bank after allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wav_buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&wav_buf);
    try @import("../core/wav.zig").write(&writer, 48_000, 1, &.{ 0.25, -0.25 }, .pcm16);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tone.wav", .data = writer.buffered() });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseForAllocationTest, .{tmp.dir});
}

test "round-robin members all reach the bank, out-of-range ones do not" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wav_buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&wav_buf);
    try @import("../core/wav.zig").write(&writer, 48_000, 1, &.{ 0.25, -0.25 }, .pcm16);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "rr.wav", .data = writer.buffered() });
    var bank = try parse(std.testing.allocator, std.testing.io, tmp.dir,
        \\<region> sample=rr.wav seq_length=2 seq_position=1
        \\<region> sample=rr.wav seq_length=2 seq_position=2
        \\<region> sample=rr.wav seq_length=2 seq_position=3
        \\<region> sample=rr.wav seq_length=255 seq_position=65535
        \\<region> sample=rr.wav seq_length=65535 seq_position=1
        \\<region> sample=rr.wav seq_length=65535 seq_position=65535
        \\<region> sample=rr.wav seq_length=0 seq_position=0
    , "Kalimba", 48_000);
    defer bank.deinit();
    // Position 3 of 2 can never come up in the player's rotation, so it is
    // dropped rather than loaded as a silent region.
    try std.testing.expectEqual(@as(usize, 2), bank.presets[0].regions.len);
    try std.testing.expectEqual(@as(u8, 1), bank.presets[0].regions[0].seq_position);
    try std.testing.expectEqual(@as(u8, 2), bank.presets[0].regions[1].seq_position);
    try std.testing.expectEqual(@as(u8, 2), bank.presets[0].regions[1].seq_length);
}

test "a region's volume overrides the scope above it, and global_volume stacks" {
    // SFZ: `volume` at region scope replaces the group/global one, while
    // `global_volume` is a separate figure that adds on top of it. Both were
    // accumulated into one field, so a pack that sets `volume` at two scopes
    // played at their sum - -9 dB where the file asks for -3.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wav_buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&wav_buf);
    try @import("../core/wav.zig").write(&writer, 48_000, 1, &.{ 0.25, -0.25 }, .pcm16);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tone.wav", .data = writer.buffered() });

    const gainOf = struct {
        fn f(dir: std.Io.Dir, text: []const u8) !f32 {
            var bank = try parse(std.testing.allocator, std.testing.io, dir, text, "T", 48_000);
            defer bank.deinit();
            return bank.presets[0].regions[0].attenuation_gain;
        }
    }.f;

    const overridden = try gainOf(tmp.dir, "<global>\nvolume=-6\n<region>\nsample=tone.wav\nvolume=-3\n");
    try std.testing.expectApproxEqRel(std.math.pow(f32, 10, -3.0 / 20.0), overridden, 1e-4);

    // `global_volume` is the other opcode, and it does stack - what every
    // VCSL patch relies on.
    const stacked = try gainOf(tmp.dir, "<global>\nglobal_volume=2\n<region>\nsample=tone.wav\nvolume=10\n");
    try std.testing.expectApproxEqRel(std.math.pow(f32, 10, 12.0 / 20.0), stacked, 1e-4);
}

test "SFZ mallet layers crossfade at constant power and organ ignores strike strength" {
    var soft: Settings = .{};
    var hard: Settings = .{};
    try apply(&soft, "xfout_lovel", "70");
    try apply(&soft, "xfout_hivel", "100");
    try apply(&hard, "xfin_lovel", "70");
    try apply(&hard, "xfin_hivel", "100");
    for (0..128) |i| {
        const v: u8 = @intCast(i);
        const a = soft.velocity.gain(v, 0.6);
        const b = hard.velocity.gain(v, 0.6);
        try std.testing.expectApproxEqAbs(@as(f32, 0.36), a * a + b * b, 1e-6);
        if (v <= 70) try std.testing.expectEqual(@as(f32, 0), b);
        if (v >= 100) try std.testing.expectEqual(@as(f32, 0), a);
    }
    try apply(&soft, "amp_veltrack", "0");
    try std.testing.expectEqual(@as(f32, 1), soft.velocity.gain(25, 0.2));
}
