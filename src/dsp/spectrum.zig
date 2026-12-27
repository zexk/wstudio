const std = @import("std");
const types = @import("../core/types.zig");
const fft = @import("fft.zig");

pub const num_bands = 80;
pub const default_fft_size = 2048;
pub const default_hop_size = 1024;

const Sample = types.Sample;

/// The EQ, filter and bus views all label 20 Hz and 20 kHz at their
/// endpoints. Match those coordinates regardless of the project rate.
pub fn frequencyColumn(hz: f32, columns: usize) usize {
    if (columns < 2) return 0;
    const t = @log10(std.math.clamp(hz, 20, 20_000) / 20) / 3;
    return @intFromFloat(@round(t * @as(f32, @floatFromInt(columns - 1))));
}

pub const BandRange = struct {
    first_bin: usize,
    last_bin: usize,
};

pub const SpectrumSnapshot = struct {
    bins: [num_bands]f32,
};

pub const SpectrumAnalyzer = struct {
    fft_size: usize,
    hop_size: usize,
    sample_rate: u32,

    buffer: [][2]Sample,
    accumulated: usize,

    real: []f32,
    imag: []f32,
    window: []f32,
    mags: []f32,

    bands: [num_bands]?BandRange,
    band_mags: [num_bands]f32,

    active: std.atomic.Value(bool),
    /// Distinguish the reset floor from a complete, silent FFT.
    has_frame: std.atomic.Value(bool) = .init(false),
    gen: std.atomic.Value(u32),
    bin_atomics: [num_bands]std.atomic.Value(u32),

    pub fn init(allocator: std.mem.Allocator, sample_rate: u32) !SpectrumAnalyzer {
        return initConfig(allocator, sample_rate, default_fft_size, default_hop_size);
    }

    pub fn initConfig(allocator: std.mem.Allocator, sample_rate: u32, fsize: usize, hsize: usize) !SpectrumAnalyzer {
        if (fsize < 2 or !std.math.isPowerOfTwo(fsize) or hsize == 0 or hsize > fsize)
            return error.InvalidConfig;
        const buffer = try allocator.alloc([2]Sample, fsize);
        errdefer allocator.free(buffer);
        const real = try allocator.alloc(f32, fsize);
        errdefer allocator.free(real);
        const imag = try allocator.alloc(f32, fsize);
        errdefer allocator.free(imag);
        const window = try allocator.alloc(f32, fsize);
        errdefer allocator.free(window);
        const mags = try allocator.alloc(f32, fsize / 2 + 1);
        errdefer allocator.free(mags);

        var self: SpectrumAnalyzer = .{
            .fft_size = fsize,
            .hop_size = hsize,
            .sample_rate = @max(sample_rate, 1),
            .buffer = buffer,
            .accumulated = 0,
            .real = real,
            .imag = imag,
            .window = window,
            .mags = mags,
            .bands = undefined,
            .band_mags = undefined,
            .active = std.atomic.Value(bool).init(false),
            .gen = std.atomic.Value(u32).init(0),
            // Seed at toDb's silence floor, not bit-pattern 0 (= 0.0dB): a
            // snapshot taken before the first analyze() lands must read as
            // silence, or the view paints every band pinned at the 0dB line.
            .bin_atomics = .{std.atomic.Value(u32).init(@bitCast(@as(f32, -120.0)))} ** num_bands,
        };
        @memset(self.buffer, @splat(0));
        for (self.window, 0..) |*w, i| {
            // Periodic Hann gives the same half-scale coherent gain at every FFT size.
            w.* = 0.5 * (1.0 - std.math.cos(2.0 * std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(fsize))));
        }
        self.precomputeBands();
        return self;
    }

    pub fn deinit(self: *SpectrumAnalyzer, allocator: std.mem.Allocator) void {
        allocator.free(self.buffer);
        allocator.free(self.real);
        allocator.free(self.imag);
        allocator.free(self.window);
        allocator.free(self.mags);
    }

    pub fn reset(self: *SpectrumAnalyzer) void {
        self.has_frame.store(false, .release);
        self.accumulated = 0;
        self.gen.store(self.gen.load(.acquire) +% 1, .release);
        for (&self.bin_atomics) |*bin| bin.store(@bitCast(@as(f32, -120.0)), .monotonic);
        self.gen.store(self.gen.load(.monotonic) +% 1, .release);
    }

    fn precomputeBands(self: *SpectrumAnalyzer) void {
        self.bands = @splat(null);
        const step = @as(f32, @floatFromInt(self.sample_rate)) / @as(f32, @floatFromInt(self.fft_size));
        for (1..self.mags.len) |k| {
            const hz = step * @as(f32, @floatFromInt(k));
            if (hz < 20) continue;
            if (hz > 20_000) break;
            const band = &self.bands[frequencyColumn(hz, num_bands)];
            if (band.*) |*range| {
                range.last_bin = k;
            } else band.* = .{ .first_bin = k, .last_bin = k };
        }
    }

    pub fn push(self: *SpectrumAnalyzer, samples: []const Sample) void {
        if (!self.active.load(.monotonic)) return;
        const frames = samples.len / 2;
        var src: usize = 0;
        while (src < frames) : (src += 1) {
            if (self.accumulated == self.fft_size) self.analyze();
            self.buffer[self.accumulated] = .{ samples[src * 2], samples[src * 2 + 1] };
            self.accumulated += 1;
        }
    }

    pub fn analyze(self: *SpectrumAnalyzer) void {
        if (!self.active.load(.monotonic) or self.accumulated < self.fft_size) return;

        // Pack L and R into one complex transform. A mono downmix would
        // lose side information before it reached the spectrum.
        for (self.buffer, self.real, self.imag, self.window) |pair, *r, *im, w| {
            r.* = pair[0] * w;
            im.* = pair[1] * w;
        }
        fft.fft(self.fft_size, self.real, self.imag);

        // |Z[k]|² + |Z[-k]|² = 2 (|L[k]|² + |R[k]|²). Half its square
        // root is the RMS across channels. Scale by 4/N for the Hann
        // window and single-sided display (DC and Nyquist occur once).
        const amp_norm = 2.0 / @as(f32, @floatFromInt(self.fft_size));
        for (self.mags, 0..) |*m, k| {
            const mirror = if (k == 0) 0 else self.fft_size - k;
            const power = self.real[k] * self.real[k] + self.imag[k] * self.imag[k] +
                self.real[mirror] * self.real[mirror] + self.imag[mirror] * self.imag[mirror];
            m.* = @sqrt(power) * (if (k == mirror) amp_norm * 0.5 else amp_norm);
        }
        // High bands span many more bins. Averaging a tone with its
        // silent neighbours makes its displayed peak fall with frequency.
        for (&self.band_mags, &self.bands) |*bm, maybe|
            bm.* = if (maybe) |band| std.mem.max(f32, self.mags[band.first_bin .. band.last_bin + 1]) else 0;

        fft.toDb(&self.band_mags);
        // The lowest bands can be narrower than a single FFT bin.
        // Join measured points, leaving unresolved ends at the floor.
        var previous: ?usize = null;
        for (self.bands, 0..) |band, i| {
            if (band == null) continue;
            if (previous) |prev| {
                for (prev + 1..i) |j| {
                    const t = @as(f32, @floatFromInt(j - prev)) / @as(f32, @floatFromInt(i - prev));
                    self.band_mags[j] = std.math.lerp(self.band_mags[prev], self.band_mags[i], t);
                }
            }
            previous = i;
        }

        self.gen.store(self.gen.load(.acquire) +% 1, .release);
        for (&self.bin_atomics, &self.band_mags) |*a, m| {
            a.store(@bitCast(m), .monotonic);
        }
        self.gen.store(self.gen.load(.monotonic) +% 1, .release);
        self.has_frame.store(true, .release);

        const hop = self.hop_size;
        if (self.accumulated > hop) {
            std.mem.copyForwards([2]Sample, self.buffer[0 .. self.accumulated - hop], self.buffer[hop..self.accumulated]);
            self.accumulated -= hop;
        } else {
            self.accumulated = 0;
        }
    }

    pub fn snapshot(self: *const SpectrumAnalyzer) ?SpectrumSnapshot {
        if (!self.active.load(.acquire)) return null;
        for (0..3) |_| {
            const gen1 = self.gen.load(.acquire);
            if (gen1 & 1 != 0) continue;
            var snap: SpectrumSnapshot = undefined;
            for (&snap.bins, &self.bin_atomics) |*b, *a| {
                b.* = @bitCast(a.load(.monotonic));
            }
            const gen2 = self.gen.load(.acquire);
            if (gen1 == gen2) return snap;
        }
        return null;
    }
};

test "zero sample rate falls back to a finite analyzer rate" {
    var sa = try SpectrumAnalyzer.init(std.testing.allocator, 0);
    defer sa.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), sa.sample_rate);
}

test "invalid analyzer sizes are rejected before allocation" {
    inline for ([_]struct { fft: usize, hop: usize }{
        .{ .fft = 0, .hop = 1 },
        .{ .fft = 1, .hop = 1 },
        .{ .fft = 1000, .hop = 500 },
        .{ .fft = 1024, .hop = 0 },
        .{ .fft = 1024, .hop = 2048 },
    }) |cfg| {
        try std.testing.expectError(
            error.InvalidConfig,
            SpectrumAnalyzer.initConfig(std.testing.allocator, 48_000, cfg.fft, cfg.hop),
        );
    }
}

test "push preserves samples past an FFT boundary" {
    var sa = try SpectrumAnalyzer.initConfig(std.testing.allocator, 48_000, 4, 2);
    defer sa.deinit(std.testing.allocator);
    sa.active.store(true, .monotonic);
    const samples = [_]Sample{ 0, 0, 1, 1, 2, 2, 3, 3, 4, -4, 5, -5 };

    sa.push(&samples);
    sa.analyze();

    try std.testing.expectEqualSlices([2]Sample, &.{ .{ 4, -4 }, .{ 5, -5 } }, sa.buffer[0..2]);
}

test "reset clears partial input and published bins" {
    var sa = try SpectrumAnalyzer.initConfig(std.testing.allocator, 48_000, 4, 2);
    defer sa.deinit(std.testing.allocator);
    sa.active.store(true, .monotonic);
    sa.accumulated = 3;
    sa.bin_atomics[0].store(@bitCast(@as(f32, -6.0)), .monotonic);

    sa.reset();

    try std.testing.expectEqual(@as(usize, 0), sa.accumulated);
    try std.testing.expectEqual(@as(f32, -120.0), sa.snapshot().?.bins[0]);
}

test "SpectrumAnalyzer produces non-zero output for sine" {
    var sa = try SpectrumAnalyzer.init(std.testing.allocator, 48_000);
    defer sa.deinit(std.testing.allocator);
    sa.active.store(true, .monotonic);

    const freq: f32 = 440.0;
    var block: [512]Sample = undefined;
    const sr: f32 = 48_000;

    // Fill buffer with 440 Hz sine
    for (0..8) |_| {
        for (&block, 0..) |*s, i| {
            const t = @as(f32, @floatFromInt(i / 2));
            s.* = @sin(2.0 * std.math.pi * freq * t / sr);
        }
        sa.push(&block);
        sa.analyze();
    }

    const snap = sa.snapshot();
    try std.testing.expect(snap != null);

    var max_idx: usize = 0;
    var max_val: f32 = -999.0;
    for (snap.?.bins, 0..) |val, i| {
        if (val > max_val) {
            max_val = val;
            max_idx = i;
        }
    }

    try std.testing.expect(max_val > -30.0);
    _ = &max_idx;
}

fn toneSnapshot(sr: u32, bin: usize, right_gain: f32) !SpectrumSnapshot {
    var sa = try SpectrumAnalyzer.init(std.testing.allocator, sr);
    defer sa.deinit(std.testing.allocator);
    sa.active.store(true, .release);
    var buf: [default_fft_size * 2]Sample = undefined;
    for (0..default_fft_size) |i| {
        const angle = 2 * std.math.pi * @as(f64, @floatFromInt(i * bin)) / default_fft_size;
        const x: Sample = @floatCast(@sin(angle));
        buf[i * 2] = x;
        buf[i * 2 + 1] = right_gain * x;
    }
    sa.push(&buf);
    sa.analyze();
    return sa.snapshot().?;
}

test "spectrum gives equal peaks to full-scale bass and treble tones" {
    for ([_]usize{ 8, 512, 64 }) |bin| {
        const snap = try toneSnapshot(48_000, bin, 1);
        try std.testing.expectApproxEqAbs(@as(f32, 0), std.mem.max(f32, &snap.bins), 0.01);
    }
}

test "spectrum measures both channels even when the mono sum cancels" {
    const wide = try toneSnapshot(48_000, 64, -1);
    const left = try toneSnapshot(48_000, 64, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0), std.mem.max(f32, &wide.bins), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, -3.0103), std.mem.max(f32, &left.bins), 0.01);
}

test "spectrum peaks use the editor frequency axis at every project rate" {
    for ([_]u32{ 48_000, 96_000, 192_000, 384_000 }) |sr| {
        // 12 kHz falls on an FFT bin at every rate in this list.
        const bin = default_fft_size * 12_000 / sr;
        const snap = try toneSnapshot(sr, bin, 1);
        const peak = std.mem.indexOfMax(f32, &snap.bins);
        const t = @as(f32, @floatFromInt(peak)) / (num_bands - 1);
        const shown_hz = 20 * std.math.pow(f32, 1000, t);
        try std.testing.expectApproxEqRel(@as(f32, 12_000), shown_hz, 0.045);
    }
    const low_rate = try toneSnapshot(8000, 1000, 1);
    // Nothing above the 4 kHz Nyquist limit, even with energy near it.
    for (low_rate.bins[62..]) |db| try std.testing.expectEqual(@as(f32, -120), db);
}

test "spectrum tone calibration holds for short and long FFT windows" {
    for ([_]usize{ 64, 256, 2048 }) |size| {
        var analyzer = try SpectrumAnalyzer.initConfig(std.testing.allocator, 48_000, size, size / 2);
        defer analyzer.deinit(std.testing.allocator);
        analyzer.active.store(true, .release);
        for (0..size) |i| {
            const x = @sin(std.math.pi / 4.0 * @as(f32, @floatFromInt(i % 8)));
            analyzer.push(&.{ x, x });
        }
        analyzer.analyze();
        const snap = analyzer.snapshot().?;
        try std.testing.expectApproxEqAbs(@as(f32, 0), std.mem.max(f32, &snap.bins), 0.001);
    }
}
