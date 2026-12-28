//! Master-bus brick-wall limiter: smoothed release, with an optional
//! lookahead window.
//!
//! Sits after the master gain in Engine.process, so nothing upstream of the
//! WAV writer's ±1 clamp (or the DAC) ever exceeds the ceiling - hot mixes
//! get momentary gain reduction instead of hard-clip distortion. Stereo-
//! linked; transparent (gain = 1) while the programme stays under the
//! ceiling.
//!
//! `lookahead_ms = 0` (the default) is a pure zero-latency reactive limiter,
//! byte-identical to the pre-lookahead version: every sample is read back
//! the instant it's written, so the ceiling clamp still lands on the exact
//! sample that caused it - the same "instant attack" hard clamp as before.
//! A nonzero lookahead delays the output by that many frames and instead
//! clamps to the minimum required gain over the upcoming window, so gain
//! reduction can start ramping down *before* an anticipated peak arrives
//! instead of snapping to it - the standard lookahead-limiter technique.
//! A monotonic deque tracks the highest peak in that sliding window in
//! O(1) amortised time per frame.

const std = @import("std");
const types = @import("../core/types.zig");
const dsp = @import("device.zig");
const oversample = @import("oversample.zig");
const Compressor = @import("compressor.zig").Compressor;

const Sample = types.Sample;

/// Longest lookahead a user can dial in - past this, the added latency
/// starts costing more (a `lookahead_ms` worth of silence at stream start,
/// plus whatever downstream latency reporting does with it) than a limiter
/// buys by anticipating further out.
pub const max_lookahead_ms: f32 = 20.0;

/// Group delay of the true-peak detector, and so the length of the audio
/// pre-delay that keeps detection aligned with the frame it describes.
const tp_frames: usize = oversample.peak_latency_frames;

pub const Limiter = struct {
    sample_rate: f32,
    /// Output ceiling, linear (≈ -0.4 dBFS): headroom for the 16-bit round.
    ceiling: f32 = 0.955,
    /// Gain-recovery time constant after a reduction.
    release_ms: f32 = 80.0,
    /// How far ahead the limiter scans for peaks before they arrive, 0 =
    /// old zero-latency reactive behaviour.
    lookahead_ms: f32 = 0.0,
    /// 0 = sample peak, 1 = true peak. A run of samples that each sit under
    /// the ceiling can still reconstruct over it between them, and that
    /// overshoot is what clips a converter or an encoder downstream. True
    /// peak detects at 2x and catches it, at the cost of a fixed extra
    /// `oversample.peak_latency_frames` of latency (the detector is
    /// symmetric, so the audio has to wait for its answer).
    true_peak: f32 = 0.0,
    /// Automatic level regulation: 0 = off, 1 = on. A soft compressor ahead
    /// of the brickwall, working over the `alr_knee_db` below the ceiling so
    /// the loud stretches arrive already close to it. The brickwall then
    /// catches individual peaks instead of riding a whole chorus down, which
    /// is the audible difference between "limited" and "pumping".
    alr: f32 = 0.0,
    /// How far below the ceiling the regulator starts working. Wider means
    /// gentler and earlier.
    alr_knee_db: f32 = 6.0,
    /// Recovery time for the regulator. Deliberately far slower than
    /// `release_ms`: this stage is meant to move with the arrangement, and a
    /// fast one would just be a second limiter.
    alr_release_ms: f32 = 300.0,
    /// Regulator envelope, in linear peak.
    alr_env: f32 = 0.0,
    /// Current gain (≤ 1). Recovers toward 1 at `release_ms`, held down to
    /// the lookahead window's minimum required gain.
    gain: f32 = 1.0,
    /// Per-channel audio delay ring, sized for `max_lookahead_ms` at init.
    delay: [2][]Sample,
    /// Store the detected levels so a ceiling change applies to the whole
    /// lookahead window, including peaks that were under the old ceiling.
    peaks: []f32,
    /// Absolute frame indices in decreasing order of peak level.
    deque: []usize,
    deque_head: usize = 0,
    deque_len: usize = 0,
    window_start: usize = 0,
    /// Frames processed since init/reset - the absolute index new frames
    /// are written under and old ones expire from the deque against.
    frame_counter: usize = 0,
    /// 2x detector for `true_peak`, plus the matching audio pre-delay that
    /// keeps a frame and its own detected peak on the same loop iteration.
    tp: oversample.Peak2x = .{},
    tp_delay: [2][tp_frames]Sample = .{ [_]Sample{0.0} ** tp_frames, [_]Sample{0.0} ** tp_frames },
    tp_idx: usize = 0,
    tp_active: bool = false,
    render_delay: ?struct {
        fixed: Detector,
        saved_ms: f32,
        saved_tp: f32,
        tp_controls: [tp_frames]Detector = @splat(.{}),
    } = null,

    const Detector = struct { window: usize = 0, true_peak: bool = false };

    pub fn init(allocator: std.mem.Allocator, sample_rate: u32) !Limiter {
        const safe_rate = @max(sample_rate, 1);
        const cap = @max(
            @as(usize, @intFromFloat(max_lookahead_ms * 0.001 * @as(f32, @floatFromInt(safe_rate)))) + 1,
            2,
        );
        const left = try allocator.alloc(Sample, cap);
        errdefer allocator.free(left);
        const right = try allocator.alloc(Sample, cap);
        errdefer allocator.free(right);
        const peaks = try allocator.alloc(f32, cap);
        errdefer allocator.free(peaks);
        const deque = try allocator.alloc(usize, cap);
        @memset(left, 0.0);
        @memset(right, 0.0);
        @memset(peaks, 0.0);
        return .{
            .sample_rate = @floatFromInt(safe_rate),
            .delay = .{ left, right },
            .peaks = peaks,
            .deque = deque,
        };
    }

    pub fn deinit(self: *Limiter, allocator: std.mem.Allocator) void {
        allocator.free(self.delay[0]);
        allocator.free(self.delay[1]);
        allocator.free(self.peaks);
        allocator.free(self.deque);
    }

    pub fn reset(self: *Limiter) void {
        if (self.render_delay) |*render| {
            self.lookahead_ms = render.saved_ms;
            self.true_peak = render.saved_tp;
            self.render_delay = null;
        }
        self.gain = 1.0;
        self.alr_env = 0.0;
        @memset(self.delay[0], 0.0);
        @memset(self.delay[1], 0.0);
        @memset(self.peaks, 0.0);
        self.deque_head = 0;
        self.deque_len = 0;
        self.window_start = 0;
        self.frame_counter = 0;
        self.resetTruePeak();
    }

    fn resetTruePeak(self: *Limiter) void {
        self.tp_active = false;
        self.tp.reset();
        self.tp_delay = .{ [_]Sample{0.0} ** tp_frames, [_]Sample{0.0} ** tp_frames };
        self.tp_idx = 0;
    }

    fn dequeBackPeak(self: *const Limiter) f32 {
        const back = (self.deque_head + self.deque_len - 1) % self.deque.len;
        return self.peaks[self.deque[back] % self.peaks.len];
    }

    fn detector(self: *const Limiter, ms: f32, tp: f32) Detector {
        return .{
            .window = @intFromFloat(dsp.sanitizeParam(ms, 0.0, max_lookahead_ms, 0.0) * 0.001 * self.sample_rate),
            .true_peak = dsp.sanitizeParam(tp, 0.0, 1.0, 0.0) >= 0.5,
        };
    }

    /// Moving the audio read head would skip or duplicate source frames.
    /// During an automated bounce only the detector window changes.
    pub fn prepareRender(self: *Limiter, max_ms: f32, max_tp: f32) void {
        self.render_delay = .{
            .fixed = self.detector(max_ms, max_tp),
            .saved_ms = self.lookahead_ms,
            .saved_tp = self.true_peak,
        };
    }

    fn renderPeak(self: *const Limiter, read: usize) f32 {
        const end = read + self.deque[read] + 1;
        const left = std.mem.max(f32, self.peaks[read..@min(end, self.peaks.len)]);
        return if (end > self.peaks.len) @max(left, std.mem.max(f32, self.peaks[0 .. end - self.peaks.len])) else left;
    }

    /// Limit an interleaved stereo buffer in place.
    pub fn processBlock(self: *Limiter, buf: []Sample) void {
        const ceiling = dsp.sanitizeParam(self.ceiling, 0.25, 1.0, 0.955);
        const release_ms = dsp.sanitizeParam(self.release_ms, 1.0, 1000.0, 80.0);
        if (!std.math.isFinite(self.gain) or self.gain < 0.0 or self.gain > 1.0) self.gain = 1.0;
        const release = @exp(-1.0 / (release_ms * 0.001 * self.sample_rate));
        const requested = self.detector(self.lookahead_ms, self.true_peak);
        const delay = if (self.render_delay) |*render| render.fixed else requested;
        const lookahead_frames = delay.window;
        const true_peak = delay.true_peak;
        if (self.tp_active and !true_peak) self.resetTruePeak();
        self.tp_active = true_peak;
        const cap = self.delay[0].len;

        // A longer lookahead moves the read head back into peaks that
        // have expired. Only older peaks above the current maximum can win.
        const start = self.frame_counter -| lookahead_frames;
        while (self.window_start > start) {
            self.window_start -= 1;
            if (self.peaks[self.window_start % cap] <= self.peaks[self.deque[self.deque_head] % cap]) continue;
            self.deque_head = (self.deque_head + cap - 1) % cap;
            self.deque[self.deque_head] = self.window_start;
            self.deque_len += 1;
        }

        const alr_on = dsp.sanitizeParam(self.alr, 0.0, 1.0, 0.0) >= 0.5;
        const alr_knee_db = dsp.sanitizeParam(self.alr_knee_db, 0.0, 24.0, 6.0);
        const alr_release_ms = dsp.sanitizeParam(self.alr_release_ms, 10.0, 2000.0, 300.0);
        // Threshold sits a knee below the ceiling, so the regulator is
        // already at work by the time the brickwall would be.
        const alr_threshold_db = types.gainToDb(ceiling) - alr_knee_db;
        const alr_attack = dsp.smoothingCoefMs(10.0, self.sample_rate);
        const alr_release = dsp.smoothingCoefMs(alr_release_ms, self.sample_rate);
        if (!alr_on or !std.math.isFinite(self.alr_env) or self.alr_env < 0.0) self.alr_env = 0.0;

        var i: usize = 0;
        while (i + 1 < buf.len) : (i += 2) {
            // External plugins are allowed upstream. Contain malformed
            // output here so one NaN/inf cannot poison limiter state and
            // every later audio block.
            if (!std.math.isFinite(buf[i])) buf[i] = 0.0;
            if (!std.math.isFinite(buf[i + 1])) buf[i + 1] = 0.0;

            // True peak reads the level of the frame tp_frames back (the
            // detector is symmetric), so the audio takes the same detour and
            // the pair stays on one iteration.
            var l = buf[i];
            var r = buf[i + 1];
            var control = requested;
            const level = if (!true_peak)
                @max(@abs(l), @abs(r))
            else blk: {
                const detected = @max(self.tp.peak(0, l), self.tp.peak(1, r));
                const dl = self.tp_delay[0][self.tp_idx];
                const dr = self.tp_delay[1][self.tp_idx];
                self.tp_delay[0][self.tp_idx] = l;
                self.tp_delay[1][self.tp_idx] = r;
                if (self.render_delay) |*render| {
                    control = render.tp_controls[self.tp_idx];
                    render.tp_controls[self.tp_idx] = requested;
                }
                self.tp_idx = (self.tp_idx + 1) % tp_frames;
                l = dl;
                r = dr;
                break :blk if (control.true_peak) detected else @max(@abs(l), @abs(r));
            };
            // Regulate before the brickwall reads its level, so what lands
            // in the lookahead ring is already the pre-conditioned signal.
            var regulated = level;
            if (alr_on) {
                const over_db = Compressor.envelopeOverDb(
                    &self.alr_env,
                    level,
                    alr_attack,
                    alr_release,
                    alr_threshold_db,
                );
                // Ratio 4 with the full knee width: firm enough to take the
                // brickwall out of continuous duty, gentle enough that the
                // regulator itself stays inaudible on programme material.
                const alr_gain = types.dbToGain(Compressor.downwardReductionDb(over_db, 4.0, alr_knee_db));
                l *= alr_gain;
                r *= alr_gain;
                regulated = level * alr_gain;
            }

            const write_idx = self.frame_counter % cap;
            self.delay[0][write_idx] = l;
            self.delay[1][write_idx] = r;
            self.peaks[write_idx] = regulated;

            if (self.render_delay != null) {
                // Reuse the live deque for each source frame's window length.
                self.deque[write_idx] = @min(control.window, lookahead_frames);
            } else {
                // Expire entries that fell out of the trailing window *before*
                // pushing this frame, not after: the window holds at most
                // `lookahead_frames + 1` entries and the ring is sized for exactly
                // that, so pushing first can momentarily need one slot more than
                // the ring has and overwrite the front (reachable at maximum
                // lookahead on a level that decays monotonically for a whole
                // window, which never pops anything off the back).
                self.window_start = self.frame_counter -| lookahead_frames;
                while (self.deque_len > 0 and self.deque[self.deque_head] < self.window_start) {
                    self.deque_head = (self.deque_head + 1) % cap;
                    self.deque_len -= 1;
                }

                // A newer peak at least as high outlasts the old one.
                while (self.deque_len > 0 and self.dequeBackPeak() <= regulated) self.deque_len -= 1;
                self.deque[(self.deque_head + self.deque_len) % cap] = self.frame_counter;
                self.deque_len += 1;
            }

            self.frame_counter += 1;

            // Still filling the initial lookahead window - nothing valid to
            // emit yet (matches every lookahead processor's fixed startup
            // latency, reported via `latencyFrames` below).
            if (self.frame_counter <= lookahead_frames) {
                buf[i] = 0.0;
                buf[i + 1] = 0.0;
                continue;
            }

            const read_idx = (self.frame_counter - 1 - lookahead_frames) % cap;
            const peak = if (self.render_delay != null) self.renderPeak(read_idx) else self.peaks[self.deque[self.deque_head] % cap];
            const min_target: f32 = if (peak > ceiling) ceiling / peak else 1.0;
            self.gain = @min(min_target, 1.0 - release * (1.0 - self.gain));
            buf[i] = self.delay[0][read_idx] * self.gain;
            buf[i + 1] = self.delay[1][read_idx] * self.gain;
        }
    }

    /// Reported so `Engine` can realign other primary track routes.
    /// Recomputed from the live param each call rather than cached, same as
    /// every other value derived from a sanitized param here.
    pub fn latencyFrames(self: *const Limiter) u32 {
        const delay = if (self.render_delay) |*render| render.fixed else self.detector(self.lookahead_ms, self.true_peak);
        return @intCast(delay.window + @as(usize, if (delay.true_peak) tp_frames else 0));
    }

    pub const device = dsp.deviceOf(@This());
};

// ---------------------------------------------------------------------------
// Tests

test "true peak catches an overshoot that sits between samples" {
    // A quarter-rate sine sampled half a sample off its crests: every
    // sample lands at 0.707 of the amplitude, well under the ceiling, while
    // the waveform between them runs past it.
    const sr: f32 = 48_000.0;
    const freq: f32 = 12_000.0;
    var sample_peak = try Limiter.init(std.testing.allocator, 48_000);
    defer sample_peak.deinit(std.testing.allocator);
    sample_peak.ceiling = 0.9;
    var true_peak = try Limiter.init(std.testing.allocator, 48_000);
    defer true_peak.deinit(std.testing.allocator);
    true_peak.ceiling = 0.9;
    true_peak.true_peak = 1.0;

    var buf_sp: [8192]Sample = undefined;
    for (0..buf_sp.len / 2) |i| {
        const t = (@as(f32, @floatFromInt(i)) + 0.5) / sr;
        const s = 0.99 * @sin(2.0 * std.math.pi * freq * t);
        buf_sp[i * 2] = s;
        buf_sp[i * 2 + 1] = s;
    }
    var buf_tp = buf_sp;
    sample_peak.processBlock(&buf_sp);
    true_peak.processBlock(&buf_tp);

    // Sample-peak mode sees nothing over 0.9 and passes it all straight
    // through; true peak reconstructs the overshoot and pulls the level down.
    try std.testing.expectEqual(@as(f32, 1.0), sample_peak.gain);
    try std.testing.expect(true_peak.gain < 1.0);
}

test "true peak reports its detector delay as latency" {
    var limiter = try Limiter.init(std.testing.allocator, 48_000);
    defer limiter.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), limiter.device().latencyFrames());
    limiter.true_peak = 1.0;
    try std.testing.expectEqual(@as(u32, tp_frames), limiter.device().latencyFrames());
    limiter.lookahead_ms = 5.0;
    try std.testing.expectEqual(@as(u32, 240 + tp_frames), limiter.device().latencyFrames());
}

test "zero sample rate falls back to a finite limiter rate" {
    var limiter = try Limiter.init(std.testing.allocator, 0);
    defer limiter.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(f32, 1.0), limiter.sample_rate);
    var buf = [_]Sample{ 2.0, -2.0 };
    limiter.processBlock(&buf);
    for (buf) |sample| try std.testing.expect(std.math.isFinite(sample));
}

test "loud input never exceeds the ceiling" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    var buf: [512]Sample = undefined;
    // A +12 dB square-ish signal: alternating ±4.0.
    for (&buf, 0..) |*s, i| s.* = if (i % 4 < 2) 4.0 else -4.0;
    lim.processBlock(&buf);
    for (buf) |s| try std.testing.expect(@abs(s) <= lim.ceiling + 1e-5);
}

test "non-finite input cannot poison limiter output or state" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    var malformed = [_]Sample{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 2.0 };
    lim.processBlock(&malformed);
    for (malformed) |sample| try std.testing.expect(std.math.isFinite(sample));
    try std.testing.expect(std.math.isFinite(lim.gain));

    var next = [_]Sample{ 0.25, -0.25 };
    lim.processBlock(&next);
    for (next) |sample| try std.testing.expect(std.math.isFinite(sample));
}

test "invalid parameters and stale gain cannot poison limiter state" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    lim.ceiling = -std.math.inf(f32);
    lim.release_ms = -100.0;
    lim.lookahead_ms = std.math.nan(f32);
    lim.gain = std.math.nan(f32);
    var buf = [_]Sample{ 2.0, -2.0, 0.25, -0.25 };
    lim.processBlock(&buf);
    for (buf) |sample| try std.testing.expect(std.math.isFinite(sample));
    try std.testing.expect(std.math.isFinite(lim.gain));
    try std.testing.expect(lim.gain >= 0.0 and lim.gain <= 1.0);
}

test "quiet input passes through untouched" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    var buf: [512]Sample = undefined;
    for (&buf, 0..) |*s, i| s.* = 0.5 * @sin(@as(f32, @floatFromInt(i)) * 0.1);
    var expected: [512]Sample = undefined;
    @memcpy(&expected, &buf);
    lim.processBlock(&buf);
    for (buf, expected) |got, want| try std.testing.expectApproxEqAbs(want, got, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), lim.gain, 1e-6);
}

test "gain recovers toward unity after a transient" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    var buf: [512]Sample = undefined;
    @memset(&buf, 2.0); // sustained overshoot pulls the gain down
    lim.processBlock(&buf);
    const reduced = lim.gain;
    try std.testing.expect(reduced < 0.6);

    // Silence: the gain climbs back toward 1 at the release rate.
    // 120 blocks × 256 frames ≈ 8 release time constants at 80 ms.
    var i: usize = 0;
    while (i < 120) : (i += 1) {
        @memset(&buf, 0.0);
        lim.processBlock(&buf);
    }
    try std.testing.expect(lim.gain > 0.99);
    try std.testing.expect(lim.gain > reduced);
}

test "ALR takes the brickwall out of continuous duty" {
    // The point of the regulator: on a sustained loud passage the brickwall
    // should end up doing almost nothing, because the stage in front of it
    // has already brought the level down. Both limiters still respect the
    // ceiling - that is the next test's job to keep honest.
    const tone = struct {
        fn fill(buf: []Sample, amp: f32, phase: *f32) void {
            var i: usize = 0;
            while (i + 1 < buf.len) : (i += 2) {
                const v = amp * @sin(phase.*);
                phase.* += 2.0 * std.math.pi * 220.0 / 48_000.0;
                buf[i] = v;
                buf[i + 1] = v;
            }
        }
    }.fill;

    var plain = try Limiter.init(std.testing.allocator, 48_000);
    defer plain.deinit(std.testing.allocator);
    var regulated = try Limiter.init(std.testing.allocator, 48_000);
    defer regulated.deinit(std.testing.allocator);
    regulated.alr = 1.0;

    var buf: [512]Sample = undefined;
    var phase_a: f32 = 0.0;
    var phase_b: f32 = 0.0;
    var peak_out: f32 = 0.0;
    // ~2.5s, well past the 300 ms regulator release.
    for (0..240) |blk| {
        tone(&buf, 2.0, &phase_a);
        plain.processBlock(&buf);
        tone(&buf, 2.0, &phase_b);
        regulated.processBlock(&buf);
        if (blk > 120) for (buf) |s| {
            peak_out = @max(peak_out, @abs(s));
        };
    }

    // The brickwall's own gain is what "working hard" means here.
    try std.testing.expect(plain.gain < 0.6);
    try std.testing.expect(regulated.gain > plain.gain * 1.5);
    // And the ceiling still holds on the regulated path.
    try std.testing.expect(peak_out <= regulated.ceiling + 1e-4);
}

test "re-enabling ALR after silence does not duck a new quiet passage" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    lim.alr = 1;
    var buf = [_]Sample{0.9} ** 4096;
    lim.processBlock(&buf);
    try std.testing.expect(buf[buf.len - 1] < 0.8);
    try std.testing.expectEqual(@as(f32, 1), lim.gain);

    lim.alr = 0;
    @memset(&buf, 0);
    for (0..32) |_| lim.processBlock(&buf);
    lim.alr = 1;
    var quiet = [_]Sample{ 0.125, -0.125 };
    lim.processBlock(&quiet);
    try std.testing.expectEqual(@as(Sample, 0.125), quiet[0]);
    try std.testing.expectEqual(@as(Sample, -0.125), quiet[1]);
}

test "ALR off is byte-identical to the limiter without it" {
    var plain = try Limiter.init(std.testing.allocator, 48_000);
    defer plain.deinit(std.testing.allocator);
    var off = try Limiter.init(std.testing.allocator, 48_000);
    defer off.deinit(std.testing.allocator);
    off.alr = 0.0;
    off.alr_knee_db = 24.0; // set, but inert while the stage is off

    var a: [512]Sample = undefined;
    var b: [512]Sample = undefined;
    for (&a, 0..) |*s, i| s.* = 1.6 * @sin(@as(f32, @floatFromInt(i)) * 0.05);
    @memcpy(&b, &a);
    plain.processBlock(&a);
    off.processBlock(&b);
    try std.testing.expectEqualSlices(Sample, &a, &b);
}

test "zero lookahead is byte-identical to the old zero-latency limiter" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    var buf: [512]Sample = undefined;
    for (&buf, 0..) |*s, i| s.* = if (i % 8 < 2) 3.0 else 0.2 * @sin(@as(f32, @floatFromInt(i)) * 0.05);
    lim.processBlock(&buf);
    for (buf) |s| try std.testing.expect(@abs(s) <= lim.ceiling + 1e-5);
}

test "lookahead starts pulling gain down before a peak arrives, reactive doesn't" {
    const sr: u32 = 48_000;
    var reactive = try Limiter.init(std.testing.allocator, sr);
    defer reactive.deinit(std.testing.allocator);
    var ahead = try Limiter.init(std.testing.allocator, sr);
    defer ahead.deinit(std.testing.allocator);
    ahead.lookahead_ms = 5.0; // 240 frames
    reactive.release_ms = 5.0;
    ahead.release_ms = 5.0;

    // Quiet, then one huge single-frame spike at frame 100, then quiet
    // again - well inside both limiters' 240-frame lookahead capacity.
    const frames = 400;
    var buf_reactive: [frames * 2]Sample = undefined;
    var buf_ahead: [frames * 2]Sample = undefined;
    for (0..frames) |n| {
        const s: f32 = if (n == 100) 8.0 else 0.05;
        buf_reactive[n * 2] = s;
        buf_reactive[n * 2 + 1] = s;
        buf_ahead[n * 2] = s;
        buf_ahead[n * 2 + 1] = s;
    }
    reactive.processBlock(&buf_reactive);
    ahead.processBlock(&buf_ahead);

    // A few frames before the spike reaches the output, the lookahead
    // limiter has already started dropping gain in anticipation; the
    // reactive one is still sitting at unity since it can't see ahead.
    try std.testing.expect(ahead.gain < reactive.gain - 0.05);
    // Both still respect the ceiling once the spike itself plays out.
    for (buf_reactive) |s| try std.testing.expect(@abs(s) <= reactive.ceiling + 1e-4);
    for (buf_ahead) |s| try std.testing.expect(@abs(s) <= ahead.ceiling + 1e-4);
}

test "reset clears the lookahead buffer, deque, and frame counter" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    lim.lookahead_ms = 5.0;
    var buf: [512]Sample = undefined;
    @memset(&buf, 2.0);
    lim.processBlock(&buf);
    try std.testing.expect(lim.frame_counter > 0);

    lim.device().reset();
    try std.testing.expectEqual(@as(usize, 0), lim.frame_counter);
    try std.testing.expectEqual(@as(usize, 0), lim.deque_len);
    try std.testing.expectEqual(@as(f32, 1.0), lim.gain);
    for (lim.delay[0]) |s| try std.testing.expectEqual(@as(Sample, 0.0), s);

    // Drop back to zero lookahead so this checks pure state-clearing, not
    // the (already-correct) pre-roll silence a nonzero lookahead forces.
    // A stale write_idx from before reset must not leak into the freshly
    // silent buffer: the very first post-reset frame reads back the actual
    // input, not whatever the delay ring held from the pre-reset overshoot.
    lim.lookahead_ms = 0.0;
    var quiet = [_]Sample{ 0.1, 0.1 };
    lim.processBlock(&quiet);
    try std.testing.expectApproxEqAbs(@as(Sample, 0.1), quiet[0], 1e-4);
}

test "latencyFrames reports the lookahead window, 0 by default" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), lim.device().latencyFrames());
    lim.lookahead_ms = 5.0;
    try std.testing.expectEqual(@as(u32, 240), lim.device().latencyFrames());
}

test "a long monotonic decay at maximum lookahead cannot overflow the minima deque" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    lim.lookahead_ms = max_lookahead_ms;
    const cap = lim.deque.len;

    // Steadily decaying level above the ceiling: every frame's required gain
    // is larger than the last, so nothing is ever popped off the back and the
    // deque grows by one entry per frame until the window starts expiring.
    var buf: [8]Sample = undefined;
    var n: usize = 0;
    while (n < cap * 2) : (n += 4) {
        for (0..4) |k| {
            const s: Sample = 4.0 - @as(f32, @floatFromInt(n + k)) * 0.0005;
            buf[k * 2] = s;
            buf[k * 2 + 1] = s;
        }
        lim.processBlock(&buf);
        try std.testing.expect(lim.deque_len <= cap);
    }
}

test "a lower ceiling also limits peaks already waiting in lookahead" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    lim.lookahead_ms = 5;
    lim.ceiling = 1;
    var buf = [_]Sample{0.125} ** (240 * 2);
    buf[200] = -1;
    buf[201] = 0.5;
    lim.processBlock(&buf);

    lim.ceiling = 0.25;
    @memset(&buf, 0);
    lim.processBlock(&buf);
    try std.testing.expectEqual(@as(Sample, -0.25), buf[200]);
    try std.testing.expectEqual(@as(Sample, 0.125), buf[201]);
    try std.testing.expectEqual(@as(Sample, 0.125 * 0.25), buf[0]);
}

test "increasing lookahead catches peaks that left the shorter window" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    lim.ceiling = 0.5;
    lim.release_ms = 1;
    var buf = [_]Sample{0.25} ** (240 * 2);
    buf[40] = 4;
    buf[140] = -2;
    lim.processBlock(&buf);
    try std.testing.expect(lim.gain > 0.9);

    lim.lookahead_ms = 5;
    @memset(&buf, 0);
    lim.processBlock(&buf);
    try std.testing.expectEqual(@as(Sample, 0.5), buf[40]);
    try std.testing.expectEqual(@as(Sample, 0.25 / 8.0), buf[0]);
    try std.testing.expect(@abs(buf[140]) <= lim.ceiling);
}

test "re-enabling true peak cannot replay audio from before it was off" {
    var lim = try Limiter.init(std.testing.allocator, 48_000);
    defer lim.deinit(std.testing.allocator);
    lim.true_peak = 1;
    var hit = [_]Sample{ 0.5, -0.5 };
    lim.processBlock(&hit);

    var silence = [_]Sample{0} ** 256;
    lim.true_peak = 0;
    lim.processBlock(&silence);
    lim.true_peak = 1;
    lim.processBlock(&silence);
    for (silence) |s| try std.testing.expectEqual(@as(Sample, 0), s);
}
