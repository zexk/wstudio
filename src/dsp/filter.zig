//! Multimode resonant filter with drive and dry/wet mix.

const std = @import("std");
const types = @import("../core/types.zig");
const dsp = @import("device.zig");

pub const Filter = struct {
    /// 0 = low-pass, 1 = high-pass, 2 = band-pass.
    mode: f32 = 0,
    cutoff_hz: f32 = 1000,
    resonance: f32 = 0.7,
    drive_db: f32 = 0,
    mix: f32 = 1,
    sample_rate: f32,
    low: [2]f32 = .{ 0, 0 },
    band: [2]f32 = .{ 0, 0 },

    pub fn init(sample_rate: u32) Filter {
        return .{ .sample_rate = @floatFromInt(@max(sample_rate, 1000)) };
    }

    const Design = struct {
        f: f32,
        damping: f32,
        mode: u2,
        drive: f32,
        mix: f32,
    };

    fn design(self: *const Filter) Design {
        const cutoff = dsp.sanitizeParam(self.cutoff_hz, 20, @min(20_000, self.sample_rate * 0.45), 1000);
        const resonance = dsp.sanitizeParam(self.resonance, 0.1, 1.4, 0.7);
        const drive = types.dbToGain(dsp.sanitizeParam(self.drive_db, 0, 24, 0));
        const mix = dsp.sanitizeParam(self.mix, 0, 1, 1);
        const mode: u2 = @intFromFloat(std.math.clamp(@round(dsp.sanitizeParam(self.mode, 0, 2, 0)), 0, 2));
        const damping = 1 / resonance;
        // Stay inside the SVF's stability boundary f² + 2*f*damping < 4.
        const f_stable_max = 0.95 * (-damping + @sqrt(damping * damping + 4.0));
        const f = @min(2 * @sin(std.math.pi * cutoff / self.sample_rate), f_stable_max);
        return .{ .f = f, .damping = damping, .mode = mode, .drive = drive, .mix = mix };
    }

    /// Small-signal response of the exact discrete SVF. The drive is the
    /// slope of tanh at zero. Sum the dry and wet paths before taking
    /// magnitude so partial mixes also show phase cancellation.
    pub fn responseDb(self: *const Filter, hz: f32) f32 {
        if (hz > self.sample_rate * 0.5) return -120;
        const c = self.design();
        const w = 2 * std.math.pi * @as(f64, hz) / self.sample_rate;
        const h = 1 - @cos(w);
        const s = @sin(w);
        const f: f64 = c.f;
        const df = f * c.damping;
        // Divide numerator and denominator by z^-1. Then
        // (1 - z^-1)^2 / z^-1 is just -2*(1 - cos(w)).
        const den_re = f * f + (df - 2) * h;
        const den_im = df * s;
        const num_re = switch (c.mode) {
            0 => f * f,
            1 => -2 * h,
            else => -f * h,
        };
        const num_im = if (c.mode == 2) f * s else 0;
        const re = (1 - c.mix) * den_re + c.mix * c.drive * num_re;
        const im = (1 - c.mix) * den_im + c.mix * c.drive * num_im;
        const power = (re * re + im * im) / (den_re * den_re + den_im * den_im);
        return @floatCast(10 * @log10(@max(power, 1e-12)));
    }

    pub fn processBlock(self: *Filter, buf: []types.Sample) void {
        const c = self.design();
        const f = c.f;
        const damping = c.damping;
        // Store (low + f*band/2, r*band/2) in place of the two raw SVF
        // outputs. Their squared norm cannot grow on silence, even when
        // automation switches between different stable filters every frame.
        const r = @sqrt(4 - f * f - 2 * f * damping);
        const g = f / r;
        const band_scale = 2 / r;
        const step = f * r * 0.5;

        var i: usize = 0;
        while (i + 1 < buf.len) : (i += 2) {
            inline for (0..2) |channel| {
                const dry = dsp.sanitizeParam(buf[i + channel], -16, 16, 0);
                const input = std.math.tanh(dry * c.drive);
                const low = self.low[channel] + g * self.band[channel];
                const high = input - low - damping * band_scale * self.band[channel];
                self.band[channel] += step * high;
                self.low[channel] = low + g * self.band[channel];
                const wet = switch (c.mode) {
                    0 => low,
                    1 => high,
                    else => band_scale * self.band[channel],
                };
                buf[i + channel] = std.math.clamp(dry * (1 - c.mix) + wet * c.mix, -16, 16);
            }
        }
    }

    pub fn reset(self: *Filter) void {
        self.low = .{ 0, 0 };
        self.band = .{ 0, 0 };
    }

    pub const device = dsp.deviceOf(@This());
};

test "filter modes stay finite under hostile input" {
    inline for (0..3) |mode| {
        var filter = Filter.init(48_000);
        filter.mode = mode;
        filter.cutoff_hz = 20_000;
        filter.resonance = 1.4;
        filter.drive_db = 24;
        try dsp.expectBoundedUnderNoise(&filter, 16.1);
    }
}

test "rapid resonance automation cannot amplify an impulse into a sustained burst" {
    var filter = Filter.init(48_000);
    filter.cutoff_hz = 20_000;
    var peak: f32 = 0;
    for (0..512) |i| {
        filter.resonance = if (i % 2 == 0) 0.1 else 1.4;
        var frame = [_]types.Sample{ if (i == 0) 0.5 else 0, 0 };
        filter.processBlock(&frame);
        peak = @max(peak, @abs(frame[0]));
    }
    try std.testing.expect(peak < 1);
    try std.testing.expect(@abs(filter.low[0]) < 1e-6);
    try std.testing.expect(@abs(filter.band[0]) < 1e-6);
}

test "mix zero passes input unchanged" {
    var filter = Filter.init(48_000);
    filter.mix = 0;
    var buf = [_]types.Sample{ 0.25, -0.5, 0.75, -1 };
    const expected = buf;
    filter.processBlock(&buf);
    try std.testing.expectEqualSlices(types.Sample, &expected, &buf);
}

test "low resonance and high cutoff together do not blow the filter's state up to NaN" {
    // This SVF's char.-eq. determinant is 1 - f*damping; f*damping >= 2
    // makes the (never-clamped) low/band state diverge exponentially every
    // sample instead of settling - reachable at the corner every knob can
    // independently reach (minimum resonance, near-maximum cutoff).
    inline for (0..3) |mode| {
        var filter = Filter.init(48_000);
        filter.mode = mode;
        filter.cutoff_hz = 20_000;
        filter.resonance = 0.1;
        var buf: [512]types.Sample = undefined;
        for (0..200) |_| {
            for (&buf, 0..) |*s, i| s.* = 0.1 * @sin(@as(f32, @floatFromInt(i)) * 0.3);
            filter.processBlock(&buf);
        }
        try std.testing.expect(std.math.isFinite(filter.low[0]));
        try std.testing.expect(std.math.isFinite(filter.band[0]));
        for (buf) |s| try std.testing.expect(std.math.isFinite(s));
    }
}

test "every resonance/cutoff corner stays finite under sustained resonant excitation" {
    var prng = std.Random.DefaultPrng.init(7);
    const rand = prng.random();
    for (0..200) |_| {
        var filter = Filter.init(48_000);
        filter.resonance = 0.1 + rand.float(f32) * 1.3; // full [0.1, 1.4] range
        filter.cutoff_hz = 20 + rand.float(f32) * (20_000 - 20);
        var buf: [512]types.Sample = undefined;
        for (0..50) |_| {
            for (&buf, 0..) |*s, i| s.* = 0.3 * @sin(@as(f32, @floatFromInt(i)) * 0.3);
            filter.processBlock(&buf);
        }
        try std.testing.expect(std.math.isFinite(filter.low[0]));
        try std.testing.expect(std.math.isFinite(filter.band[0]));
    }
}
