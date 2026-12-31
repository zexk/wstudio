//! Bundled acoustic sample-bank catalog. Assets stay as standard SFZ/FLAC
//! files so adding another instrument needs no new playback code. Each bank
//! names the pack it came from, because the upstreams (VCSL, FreePats and
//! VSCO 2 CE, all CC0) ship under their own licence file and their own
//! directory.

const std = @import("std");
const sfz = @import("sfz.zig");
const SampleBank = @import("soundfont.zig").SampleBank;

pub const Id = enum {
    grand,
    upright,
    harpsichord,
    pipe_organ,
    concert_harp,
    glockenspiel,
    marimba,
    vibraphone,
    xylophone,
    kalimba,
    harmonica,
    nylon_guitar,
    electric_guitar,
    ukulele,
    finger_bass,
    picked_bass,
    honky_tonk,
    tenor_sax,
    clarinet,
    recorder,
    violin_section,
    viola_section,
    cello_section,
    contrabass_pizz,
    flute,
    muted_trumpet,

    pub fn label(self: Id) []const u8 {
        return specs[@intFromEnum(self)].label;
    }

    pub fn pack(self: Id) Pack {
        return specs[@intFromEnum(self)].pack;
    }

    fn sfzFile(self: Id) []const u8 {
        return specs[@intFromEnum(self)].sfz;
    }
};

/// Every `Id` tag joined by `|`, for the `:library` usage string. Built from
/// the enum so it can't list a subset of what `stringToEnum` actually accepts
/// (it did: it named three of the ten, so seven working banks were
/// undiscoverable). The help row says `<name>` and points at the `f` picker
/// instead - past twenty-odd banks the full list is a wall, not a hint.
pub const id_names = blk: {
    var s: []const u8 = "";
    for (@typeInfo(Id).@"enum".fields, 0..) |f, i| {
        s = s ++ (if (i == 0) "" else "|") ++ f.name;
    }
    break :blk s;
};

/// The upstream a bank came from. All are CC0, but they ship separately and
/// the preset browser credits them separately.
pub const Pack = enum {
    vcsl,
    freepats,
    vsco2,

    /// Directory under the library root, which is also the tag name.
    pub fn dir(self: Pack) []const u8 {
        return @tagName(self);
    }

    pub fn author(self: Pack) []const u8 {
        return self.tags()[0];
    }

    /// Preset-picker tags, author first: the picker shares its display path
    /// with the factory synth tables, and `writeGenreTags` there skips index 0
    /// as the author. Static so the returned slice outlives the row buffer.
    pub fn tags(self: Pack) []const []const u8 {
        const vcsl_tags = [_][]const u8{ "Versilian Studios", "acoustic" };
        const freepats_tags = [_][]const u8{ "FreePats", "acoustic" };
        const vsco2_tags = [_][]const u8{ "Versilian Studios", "orchestral", "acoustic" };
        return switch (self) {
            .vcsl => &vcsl_tags,
            .freepats => &freepats_tags,
            .vsco2 => &vsco2_tags,
        };
    }
};

/// Display name, pack and on-disk SFZ filename per `Id`, in tag order. A label
/// is at most 20 bytes: `sfz.parse` truncates it there.
// zig fmt: off
const specs = [_]struct { label: []const u8, pack: Pack, sfz: []const u8 }{
    .{ .label = "Grand Piano",         .pack = .vcsl,      .sfz = "Grand Piano, K.sfz" },
    .{ .label = "Upright Piano",       .pack = .vcsl,      .sfz = "Upright Piano, Y.sfz" },
    .{ .label = "Italian Harpsichord", .pack = .vcsl,      .sfz = "Harpsichord, Italian.sfz" },
    .{ .label = "Pipe Organ",          .pack = .vcsl,      .sfz = "Pipe Organ - Quiet.sfz" },
    .{ .label = "Concert Harp",        .pack = .vcsl,      .sfz = "Concert Harp.sfz" },
    .{ .label = "Glockenspiel",        .pack = .vcsl,      .sfz = "Glockenspiel.sfz" },
    .{ .label = "Marimba",             .pack = .vcsl,      .sfz = "Marimba.sfz" },
    .{ .label = "Vibraphone",          .pack = .vcsl,      .sfz = "Vibraphone - Soft Mallets.sfz" },
    .{ .label = "Xylophone",           .pack = .vcsl,      .sfz = "Xylophone - Medium Mallets.sfz" },
    .{ .label = "Kenyan Kalimba",      .pack = .vcsl,      .sfz = "Kalimba, Kenya.sfz" },
    .{ .label = "Harmonica",           .pack = .vcsl,      .sfz = "Harmonica.sfz" },
    .{ .label = "Nylon String Guitar", .pack = .freepats,  .sfz = "Nylon String Guitar.sfz" },
    .{ .label = "Electric Guitar",     .pack = .freepats,  .sfz = "Electric Guitar.sfz" },
    .{ .label = "Tenor Ukulele",       .pack = .freepats,  .sfz = "Tenor Ukulele.sfz" },
    .{ .label = "Finger Bass",         .pack = .freepats,  .sfz = "Finger Bass.sfz" },
    .{ .label = "Picked Bass",         .pack = .freepats,  .sfz = "Picked Bass.sfz" },
    .{ .label = "Honky-Tonk Piano",    .pack = .freepats,  .sfz = "Honky-Tonk Piano.sfz" },
    .{ .label = "Tenor Saxophone",     .pack = .freepats,  .sfz = "Tenor Saxophone.sfz" },
    .{ .label = "Clarinet",            .pack = .freepats,  .sfz = "Clarinet.sfz" },
    .{ .label = "Soprano Recorder",    .pack = .freepats,  .sfz = "Soprano Recorder.sfz" },
    .{ .label = "Violin Section",      .pack = .vsco2,     .sfz = "Violin Section.sfz" },
    .{ .label = "Viola Section",       .pack = .vsco2,     .sfz = "Viola Section.sfz" },
    .{ .label = "Cello Section",       .pack = .vsco2,     .sfz = "Cello Section.sfz" },
    .{ .label = "Contrabass Pizzicato",.pack = .vsco2,     .sfz = "Contrabass Pizzicato.sfz" },
    .{ .label = "Flute",               .pack = .vsco2,     .sfz = "Flute.sfz" },
    .{ .label = "Muted Trumpet",       .pack = .vsco2,     .sfz = "Muted Trumpet.sfz" },
};
// zig fmt: on

comptime {
    if (specs.len != @typeInfo(Id).@"enum".fields.len) @compileError("specs must cover every Id");
}

pub fn load(allocator: std.mem.Allocator, io: std.Io, id: Id, sample_rate: u32) !SampleBank {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try findRoot(allocator, io, &path_buf);
    var root_dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer root_dir.close(io);
    // The pack directory, not the library root: an SFZ names its samples
    // relative to itself, so it has to be read and resolved from there.
    var dir = try root_dir.openDir(io, id.pack().dir(), .{});
    defer dir.close(io);
    const text = try dir.readFileAlloc(io, id.sfzFile(), allocator, .limited(1024 * 1024));
    defer allocator.free(text);
    const bank = try sfz.parse(allocator, io, dir, text, id.label(), sample_rate);
    // Keep dynamics within each bank. FreePats winds arrive near full scale,
    // while the orchestral takes leave considerable room for ensemble playing.
    const trim: f32 = switch (id) {
        .grand => 0.51,
        .concert_harp => 0.56,
        .kalimba => 1,
        .upright => 0.41,
        .harpsichord => 1.15,
        .pipe_organ => 0.4,
        .glockenspiel, .marimba, .xylophone => 0.72,
        .vibraphone => 0.76,
        .harmonica => 0.88,
        .nylon_guitar, .electric_guitar => 0.3,
        .honky_tonk => 0.34,
        .ukulele => 0.6,
        .finger_bass => 0.47,
        .picked_bass => 0.58,
        .tenor_sax => 0.29,
        .clarinet => 0.22,
        .recorder => 0.18,
        .violin_section => 1.8,
        .viola_section, .cello_section => 0.58,
        .contrabass_pizz => 2,
        .flute => 1.4,
        .muted_trumpet => 1.55,
    };
    for (bank.presets[0].regions) |*region| {
        region.attenuation_gain *= trim;
        // A few fortissimo takes already exceed full scale with SFZ gain.
        // Leave headroom for interpolation without raising softer takes.
        if (region.attenuation_gain > 0.82) {
            var peak: f32 = 0;
            for (bank.sample_data[region.start..region.poolEnd()]) |s| peak = @max(peak, @abs(s));
            if (peak * region.attenuation_gain > 0.82) region.attenuation_gain = 0.82 / peak;
        }
    }
    return bank;
}

fn findRoot(allocator: std.mem.Allocator, io: std.Io, buf: []u8) ![]const u8 {
    const dev = "src/assets/library";
    if (std.Io.Dir.cwd().access(io, dev, .{})) |_| return dev else |_| {}
    const exe_dir = try std.process.executableDirPathAlloc(io, allocator);
    defer allocator.free(exe_dir);
    return rootNearExecutable(io, buf, exe_dir);
}

fn rootNearExecutable(io: std.Io, buf: []u8, exe_dir: []const u8) ![]const u8 {
    const installed = try std.fmt.bufPrint(buf, "{s}/../share/wstudio/library", .{exe_dir});
    if (std.Io.Dir.cwd().access(io, installed, .{})) |_| return installed else |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    }
    return std.fmt.bufPrint(buf, "{s}/share/wstudio/library", .{exe_dir});
}

test "bundled library resolves installed and flat archive layouts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const root = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var directory_buf: [320]u8 = undefined;
    const installed_dir = try std.fmt.bufPrint(&directory_buf, "{s}/prefix/share/wstudio/library", .{root});
    try std.Io.Dir.cwd().createDirPath(std.testing.io, installed_dir);
    var exe_buf: [280]u8 = undefined;
    const exe_dir = try std.fmt.bufPrint(&exe_buf, "{s}/prefix/bin", .{root});
    try std.Io.Dir.cwd().createDirPath(std.testing.io, exe_dir);
    var expected_buf: [320]u8 = undefined;
    const installed = try std.fmt.bufPrint(&expected_buf, "{s}/../share/wstudio/library", .{exe_dir});
    var actual_buf: [320]u8 = undefined;
    try std.testing.expectEqualStrings(installed, try rootNearExecutable(std.testing.io, &actual_buf, exe_dir));

    const flat = try std.fmt.bufPrint(&directory_buf, "{s}/archive/share/wstudio/library", .{root});
    try std.Io.Dir.cwd().createDirPath(std.testing.io, flat);
    const flat_exe_dir = try std.fmt.bufPrint(&exe_buf, "{s}/archive", .{root});
    try std.testing.expectEqualStrings(flat, try rootNearExecutable(std.testing.io, &actual_buf, flat_exe_dir));
}

test "bundled catalog loads every patch" {
    inline for (std.enums.values(Id)) |id| {
        var bank = try load(std.testing.allocator, std.testing.io, id, 48_000);
        defer bank.deinit();
        try std.testing.expectEqual(@as(usize, 1), bank.presets.len);
        // Enough to be a real multisample rather than one stretched note. The
        // sparsest bank shipped is the harmonica at 8 regions - a diatonic
        // instrument has fewer notes to sample than a piano has.
        try std.testing.expect(bank.presets[0].regions.len >= 8);
        try std.testing.expect(bank.sample_data.len > 48_000);
        var peak: f32 = 0;
        for (bank.sample_data) |sample| {
            try std.testing.expect(std.math.isFinite(sample));
            peak = @max(peak, @abs(sample));
        }
        try std.testing.expect(peak > 0.01);
    }
}

test "bundled chord instruments leave headroom at full velocity" {
    const Player = @import("soundfont_player.zig").SoundfontPlayer;
    for ([_]Id{
        .grand,        .upright,    .honky_tonk,   .harpsichord,     .pipe_organ,
        .concert_harp, .vibraphone, .nylon_guitar, .electric_guitar, .ukulele,
    }) |id| {
        var player = Player.init(std.testing.allocator, 48_000);
        defer player.deinit();
        try player.loadBuiltin(std.testing.io, id);
        const range = player.presetKeyRange().?;
        // Ukulele has two isolated percussion keys below its pitched range.
        const low = if (id == .ukulele) 58 else range.lo;
        for ([_][4]u7{
            .{ 43, 50, 53, 58 }, .{ 46, 50, 53, 58 }, .{ 47, 54, 57, 62 },
            .{ 50, 57, 60, 65 }, .{ 54, 61, 64, 69 }, .{ 60, 67, 70, 75 },
            .{ 61, 64, 68, 71 }, .{ 62, 69, 72, 77 }, .{ 64, 68, 71, 76 },
            .{ 68, 75, 78, 83 }, .{ 69, 76, 79, 84 }, .{ 77, 84, 87, 92 },
        }) |notes| {
            if (notes[0] < low or notes[3] > range.hi) continue;
            player.resetAll();
            for (notes) |note| player.trigger(note, 1, 0);
            var peak: f32 = 0;
            // Hold through the slowest pipes speaking together.
            for (0..100) |_| {
                var block = [_]f32{0} ** (240 * 2);
                player.processBlock(&block);
                for (block) |s| peak = @max(peak, @abs(s));
            }
            if (peak < 0.05 or peak >= 1) {
                std.debug.print("{s} at MIDI {any} peaked at {d}\n", .{ id.label(), notes, peak });
                return error.UnbalancedChord;
            }
        }
    }
}

fn expectPitchedStrikes(id: Id, keys: []const u7, velocity: f32) !void {
    const Player = @import("soundfont_player.zig").SoundfontPlayer;
    const sr = 48_000;
    const start = sr / 10;
    const frames = sr / 20;
    var player = Player.init(std.testing.allocator, sr);
    defer player.deinit();
    try player.loadBuiltin(std.testing.io, id);
    for (keys) |key| {
        player.resetAll();
        player.trigger(key, velocity, 0);
        var block = [_]f32{0} ** ((start + frames) * 2);
        player.processBlock(&block);

        // Skip the attack. At least a third of the energy from 100 to 150 ms
        // should be at the played pitch, even with bright mallet overtones.
        const ring = block[start * 2 ..];
        const step = 2 * std.math.pi * @import("../midi.zig").noteToFreq(key) / sr;
        var re: f32 = 0;
        var im: f32 = 0;
        var energy: f32 = 0;
        for (0..frames) |i| {
            const x = ring[i * 2] + ring[i * 2 + 1];
            const phase = step * @as(f32, @floatFromInt(i));
            re += x * @cos(phase);
            im += x * @sin(phase);
            energy += x * x;
        }
        const fundamental = 2 * (re * re + im * im) / frames;
        errdefer std.debug.print("{s} at MIDI {d}, fundamental share {d}\n", .{ id.label(), key, fundamental / energy });
        try std.testing.expect(fundamental > energy / 3);
    }
}

test "bundled high kalimba strikes sound the played pitch" {
    try expectPitchedStrikes(.kalimba, &.{ 83, 84 }, 1);
}

test "bundled soft upper marimba strikes sound above the rumble" {
    try expectPitchedStrikes(.marimba, &.{ 89, 96 }, 0.12);
}

test "bundled low vibraphone strikes ring at the played pitch" {
    for ([_]f32{ 0.25, 1 }) |velocity| {
        try expectPitchedStrikes(.vibraphone, &.{ 53, 55, 56, 58 }, velocity);
    }
}

test "bundled soft upper grand piano strikes ring at the played pitch" {
    try expectPitchedStrikes(.grand, &.{ 105, 106 }, 0.25);
}

test "bundled looping banks kept their loop points" {
    // The FreePats winds were sampled short and loop to hold a longer note,
    // and the electric guitar loops the zones that sustain; everything else
    // was sampled long enough to play out, and must not loop at all or its
    // tail repeats. (The VSCO 2 winds are in the second camp, so this
    // is about how a bank was vendored, not about which family it belongs
    // to.) Catches a re-vendored pack that dropped its loop points, which
    // sounds like the note stopping early rather than like a parse failure.
    inline for ([_]struct { Id, bool }{
        .{ .tenor_sax, true },
        .{ .clarinet, true },
        .{ .recorder, true },
        .{ .electric_guitar, true },
        .{ .grand, false },
        .{ .nylon_guitar, false },
        .{ .flute, false },
        .{ .violin_section, false },
    }) |case| {
        var bank = try load(std.testing.allocator, std.testing.io, case[0], 48_000);
        defer bank.deinit();
        var looping: usize = 0;
        for (bank.presets[0].regions) |r| {
            if (!r.loops) continue;
            looping += 1;
            try std.testing.expect(r.loop_start >= r.start);
            try std.testing.expect(r.loop_end > r.loop_start);
            try std.testing.expect(r.loop_end <= r.end);
        }
        if (case[1]) {
            try std.testing.expect(looping > 0);
        } else {
            try std.testing.expectEqual(@as(usize, 0), looping);
        }
    }
}

test "bundled velocity fades cover every key without gain holes or hard switches" {
    for (std.enums.values(Id)) |id| {
        switch (id) {
            .concert_harp, .glockenspiel, .marimba, .tenor_sax => {},
            else => if (id.pack() != .vsco2) continue,
        }
        var bank = try load(std.testing.allocator, std.testing.io, id, 48_000);
        defer bank.deinit();
        const regions = bank.presets[0].regions;
        var lo: u8 = 127;
        var hi: u8 = 0;
        for (regions) |r| {
            lo = @min(lo, r.key_lo);
            hi = @max(hi, r.key_hi);
        }
        for (lo..@as(usize, hi) + 1) |key| {
            var power = [_]f32{0} ** 128;
            for (regions) |r| {
                if (key < r.key_lo or key > r.key_hi) continue;
                var prev: f32 = 0;
                for (&power, 0..) |*sum, v| {
                    // Hold strike gain at unity to isolate the layer weights.
                    const g = if (v >= r.vel_lo and v <= r.vel_hi) r.velocity.gain(@intCast(v), 1) else 0;
                    if (v != 0) try std.testing.expect(@abs(g - prev) < 0.25);
                    sum.* += g * g;
                    prev = g;
                }
            }
            for (power) |sum| try std.testing.expectApproxEqAbs(@as(f32, 1), sum, 1e-5);
        }
    }
}
