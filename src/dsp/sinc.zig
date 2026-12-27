//! Random-access rate conversion for trimmed audio. A table keeps the
//! trigonometry and filter setup out of the audio callback.
const std = @import("std");
const Sinc = @This();

const lobes = 12;
const resolution = 128;
const kernel = blk: {
    @setEvalBranchQuota(40_000);
    var weights: [lobes * resolution + 1]f32 = undefined;
    weights[0] = 1;
    for (1..weights.len) |i| {
        const x = std.math.pi * @as(f64, @floatFromInt(i)) / resolution;
        const window = 0.42 + 0.5 * @cos(x / lobes) + 0.08 * @cos(2 * x / lobes);
        weights[i] = @floatCast(window * @sin(x) / x);
    }
    break :blk weights;
};

table_step: f64,
radius: usize,

pub fn init(rate: f64) Sinc {
    const width = @max(1.0, rate);
    return .{
        .table_step = resolution / width,
        // Full support up to 4:1, bounded work even at extreme stretch.
        .radius = @intFromFloat(@ceil(@min(lobes * width, 48))),
    };
}

/// Both channels use the same taps. `stride` is two for interleaved stereo
/// and one for mono or planar recordings.
pub fn read(self: Sinc, left: []const f32, right: []const f32, stride: usize, position: f64, looping: bool) [2]f32 {
    const frames: isize = @intCast(left.len / stride);
    const pos = if (looping) position else std.math.clamp(position, 0, @as(f64, @floatFromInt(frames - 1)));
    const center: isize = @intFromFloat(pos);
    const radius: isize = @intCast(self.radius);
    const first = center - radius;
    const last = center + radius;
    var total: f32 = 0;
    var l: f32 = 0;
    var r: f32 = 0;
    var i = first;
    while (i <= last) : (i += 1) {
        const distance = @abs(@as(f64, @floatFromInt(i)) - pos) * self.table_step;
        const index: usize = @intFromFloat(distance);
        if (index >= kernel.len - 1) continue;
        const fraction: f32 = @floatCast(distance - @as(f64, @floatFromInt(index)));
        const weight = std.math.lerp(kernel[index], kernel[index + 1], fraction);
        total += weight;
        // A loop's taps wrap inside the loop. At a cut, extend the endpoint
        // to keep a symmetric kernel without reading a neighboring sample.
        const frame: usize = @intCast(if (i >= 0 and i < frames) i else if (looping) @mod(i, frames) else std.math.clamp(i, 0, frames - 1));
        l += left[frame * stride] * weight;
        r += right[frame * stride] * weight;
    }
    return .{ l / total, r / total };
}
