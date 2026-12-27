const std = @import("std");

pub const max_tempo_points = 64;
pub const max_meter_points = 64;
pub const max_beats_per_bar = 32;

/// Zero is checked first: `isPowerOfTwo` asserts on it instead of saying no.
pub fn isMeterDenominator(d: u8) bool {
    return d != 0 and d <= 32 and std.math.isPowerOfTwo(d);
}

pub const TempoPoint = struct {
    beat: f64,
    bpm: f64,
    ramp_to_next: bool = false,
};

pub const MeterPoint = struct {
    beat: f64,
    numerator: u8,
    denominator: u8,

    pub fn quarterBeatsPerBar(self: MeterPoint) f64 {
        return @as(f64, @floatFromInt(self.numerator)) * 4.0 / @as(f64, @floatFromInt(self.denominator));
    }
};

fn safeTempo(bpm: f64) f64 {
    return if (std.math.isFinite(bpm) and bpm > 0) bpm else 120.0;
}

fn segmentSeconds(start_bpm: f64, end_bpm: f64, total_beats: f64, elapsed_beats: f64, ramp: bool) f64 {
    if (!ramp or start_bpm == end_bpm) return elapsed_beats * 60.0 / start_bpm;
    const slope = (end_bpm - start_bpm) / total_beats;
    // Adding a tiny tempo change to the base BPM loses precision before division.
    return 60.0 / slope * std.math.log1p(slope * elapsed_beats / start_bpm);
}

pub fn secondsAtBeat(points: []const TempoPoint, default_bpm: f64, target_beat: f64) f64 {
    const target = if (std.math.isNan(target_beat) or target_beat <= 0) 0 else target_beat;
    var beat: f64 = 0;
    var bpm = safeTempo(default_bpm);
    var seconds: f64 = 0;
    for (points, 0..) |point, i| {
        if (point.beat > target) break;
        if (point.beat > beat) seconds += (point.beat - beat) * 60.0 / bpm;
        beat = point.beat;
        bpm = safeTempo(point.bpm);
        const next_beat = if (i + 1 < points.len) points[i + 1].beat else target;
        const end = @min(target, next_beat);
        if (end > beat) {
            const next_bpm = if (i + 1 < points.len) safeTempo(points[i + 1].bpm) else bpm;
            seconds += segmentSeconds(bpm, next_bpm, next_beat - beat, end - beat, point.ramp_to_next and next_beat > beat);
            beat = end;
        }
        if (beat >= target) return seconds;
    }
    return seconds + (target - beat) * 60.0 / bpm;
}

pub fn beatAtSeconds(points: []const TempoPoint, default_bpm: f64, target_seconds: f64) f64 {
    var cursor = BeatCursor.init(points, default_bpm);
    return cursor.at(target_seconds);
}

/// Increasing times within one block share the same tempo-map walk.
pub const BeatCursor = struct {
    points: []const TempoPoint,
    beat: f64 = 0,
    bpm: f64,
    seconds: f64 = 0,
    next_seconds: f64,
    slope: f64 = 0,

    pub fn init(points: []const TempoPoint, default_bpm: f64) BeatCursor {
        const bpm = safeTempo(default_bpm);
        return .{
            .points = points,
            .bpm = bpm,
            .next_seconds = if (points.len == 0) 0 else points[0].beat * 60.0 / bpm,
        };
    }

    pub fn at(self: *BeatCursor, target_seconds: f64) f64 {
        const target = if (std.math.isNan(target_seconds) or target_seconds <= 0) 0 else target_seconds;
        while (self.points.len > 0 and target >= self.next_seconds) {
            const point = self.points[0];
            self.points = self.points[1..];
            self.seconds = self.next_seconds;
            self.beat = point.beat;
            self.bpm = safeTempo(point.bpm);
            self.slope = 0;
            if (self.points.len == 0) break;
            const beats = self.points[0].beat - point.beat;
            if (beats <= 0) continue;
            const next_bpm = safeTempo(self.points[0].bpm);
            self.next_seconds += segmentSeconds(self.bpm, next_bpm, beats, beats, point.ramp_to_next);
            if (point.ramp_to_next) self.slope = (next_bpm - self.bpm) / beats;
        }
        const elapsed = target - self.seconds;
        if (self.slope == 0) return self.beat + elapsed * self.bpm / 60.0;
        return self.beat + self.bpm * std.math.expm1(elapsed * self.slope / 60.0) / self.slope;
    }
};

/// Meter changes open a new bar, even when they cut the previous bar short.
pub fn beatAtBar(points: []const MeterPoint, default_meter: MeterPoint, target_bar: u64) f64 {
    var meter = default_meter;
    var remaining = target_bar;
    for (points) |point| {
        const length = meter.quarterBeatsPerBar();
        const bars = @ceil(@max(point.beat - meter.beat, 0.0) / length);
        if (bars >= @as(f64, @floatFromInt(std.math.maxInt(u64)))) break;
        const count: u64 = @intFromFloat(bars);
        if (remaining < count) break;
        remaining -= count;
        meter = point;
    }
    return meter.beat + @as(f64, @floatFromInt(remaining)) * meter.quarterBeatsPerBar();
}

test "meter segments count partial bars and handle the last addressable bar" {
    const base = MeterPoint{ .beat = 0, .numerator = 4, .denominator = 4 };
    const changes = [_]MeterPoint{
        .{ .beat = 6, .numerator = 7, .denominator = 8 },
        .{ .beat = std.math.floatMax(f64), .numerator = 1, .denominator = 4 },
    };
    try std.testing.expectEqual(9.5, beatAtBar(&changes, base, 3));
    const last = std.math.maxInt(u64);
    try std.testing.expectEqual(@as(f64, @floatFromInt(last)) * 3.5, beatAtBar(&changes, base, last));
}

pub fn meterAt(points: []const MeterPoint, default_meter: MeterPoint, beat: f64) MeterPoint {
    var result = default_meter;
    for (points) |point| {
        if (point.beat > beat) break;
        result = point;
    }
    return result;
}

pub fn tempoAt(points: []const TempoPoint, default_bpm: f64, beat: f64) f64 {
    var bpm = safeTempo(default_bpm);
    for (points, 0..) |point, i| {
        if (point.beat > beat) break;
        bpm = safeTempo(point.bpm);
        if (point.ramp_to_next and i + 1 < points.len and beat < points[i + 1].beat) {
            const fraction = (beat - point.beat) / (points[i + 1].beat - point.beat);
            return bpm + (safeTempo(points[i + 1].bpm) - bpm) * fraction;
        }
    }
    return bpm;
}

test "tempo changes and ramps round-trip beat and seconds" {
    const points = [_]TempoPoint{
        .{ .beat = 4, .bpm = 60, .ramp_to_next = true },
        .{ .beat = 8, .bpm = 120 },
    };
    try std.testing.expectApproxEqAbs(@as(f64, 2), secondsAtBeat(&points, 120, 4), 1e-9);
    const seconds = secondsAtBeat(&points, 120, 7);
    try std.testing.expectApproxEqAbs(@as(f64, 7), beatAtSeconds(&points, 120, seconds), 1e-9);
}

test "shallow tempo ramps retain sub-beat timing in both directions" {
    for ([_]f64{ 1e-10, -1e-10 }) |delta| {
        const points = [_]TempoPoint{
            .{ .beat = 0, .bpm = 120, .ramp_to_next = true },
            .{ .beat = 64, .bpm = 120 + delta },
        };
        try std.testing.expectApproxEqAbs(@as(f64, 0.125), secondsAtBeat(&points, 120, 0.25), 1e-10);
        try std.testing.expectApproxEqAbs(@as(f64, 0.25), beatAtSeconds(&points, 120, 0.125), 1e-10);
    }
}

test "invalid positions clamp to the timeline start" {
    try std.testing.expectEqual(@as(f64, 0), secondsAtBeat(&.{}, 120, std.math.nan(f64)));
    try std.testing.expectEqual(@as(f64, 0), secondsAtBeat(&.{}, 120, -1));
    try std.testing.expectEqual(@as(f64, 0), beatAtSeconds(&.{}, 120, std.math.nan(f64)));
    try std.testing.expectEqual(@as(f64, 0), beatAtSeconds(&.{}, 120, -1));
}

test "meter denominator changes quarter-note bar length" {
    const meter = MeterPoint{ .beat = 0, .numerator = 6, .denominator = 8 };
    try std.testing.expectApproxEqAbs(@as(f64, 3), meter.quarterBeatsPerBar(), 1e-9);
}
