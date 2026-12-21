const std = @import("std");
const ws = @import("wstudio");
const zgui = @import("zgui");
const gui_style = @import("style.zig");

/// Same red/yellow/green thresholds every meter in the app uses - keep it one
/// place, or two panes drawing the same peak would grade it differently.
const meter_db_min: f32 = -50.0;
const meter_yellow_db: f32 = -6.0;
const meter_red_db: f32 = -1.0;

/// Advances `hold_db` toward `peak` (converted to dB) and lets it decay at
/// `gui_style.meter_decay_db_per_s`. Called once per frame - `meterBar` itself
/// is a pure draw and can be called any number of times off the same
/// already-updated `hold_db` (e.g. once in the transport strip, once again
/// in the tracks view's master row) without re-triggering the decay.
pub fn updateMeterHold(hold_db: *[2]f32, peak: [2]f32, dt: f32) void {
    for (0..2) |ch| {
        const db = ws.types.gainToDb(peak[ch]);
        hold_db[ch] = @max(db, hold_db[ch] - gui_style.meter_decay_db_per_s * dt);
    }
}

/// Stereo peak meter in the semantic green/yellow/red grading.
pub fn meterBar(draw_list: zgui.DrawList, origin: [2]f32, hold_db: [2]f32, bar_w: f32, bar_h: f32, gap: f32) void {
    for (0..2) |ch| {
        const y = origin[1] + @as(f32, @floatFromInt(ch)) * (bar_h + gap);
        trough(draw_list, origin[0], y, bar_w, bar_h);
        levelFill(draw_list, origin[0], y, bar_w, bar_h, dbNorm(hold_db[ch]));
    }
}

/// Stereo peak meter filled in one identity color (a track's accent)
/// instead of the transport meter's semantic gradient.
pub fn solidMeterBar(draw_list: zgui.DrawList, origin: [2]f32, hold_db: [2]f32, bar_w: f32, bar_h: f32, gap: f32, bar_color: [4]f32) void {
    for (0..2) |ch| {
        const y = origin[1] + @as(f32, @floatFromInt(ch)) * (bar_h + gap);
        bar(draw_list, origin[0], y, bar_w, bar_h, 0, dbNorm(hold_db[ch]), bar_color);
    }
}

/// The one bar every meter is built from: a pill-shaped trough, so an idle
/// meter still reads as a meter, filled between fractions `from` and `to`
/// (either order, so a bipolar reading fills out from the centre).
pub fn bar(draw_list: zgui.DrawList, x: f32, y: f32, w: f32, h: f32, from: f32, to: f32, fill: [4]f32) void {
    trough(draw_list, x, y, w, h);
    const a = std.math.clamp(@min(from, to), 0, 1);
    const b = std.math.clamp(@max(from, to), 0, 1);
    if (b > a) pill(draw_list, x + w * a, x + w * b, y, h, fill);
}

/// A translucent tint rather than a palette shade: meters sit on the
/// transport strip, on track rows and inside the darkest graph wells, and
/// any one solid shade vanishes against one of them.
fn trough(draw_list: zgui.DrawList, x: f32, y: f32, w: f32, h: f32) void {
    const c = gui_style.palette.fg3;
    pill(draw_list, x, x + w, y, h, .{ c[0], c[1], c[2], 0.16 });
}
fn pill(draw_list: zgui.DrawList, x0: f32, x1: f32, y: f32, h: f32, col: [4]f32) void {
    draw_list.addRectFilled(.{ .pmin = .{ x0, y }, .pmax = .{ x1, y + h }, .col = gui_style.color(col), .rounding = h * 0.5 });
}

fn dbNorm(db: f32) f32 {
    return std.math.clamp((db - meter_db_min) / -meter_db_min, 0, 1);
}

/// One pill the length of the reading, each grading zone clipped out of it,
/// so the colors change at the thresholds but the ends stay round.
fn levelFill(draw_list: zgui.DrawList, x: f32, y: f32, w: f32, h: f32, norm: f32) void {
    if (norm <= 0) return;
    const theme = &gui_style.palette;
    const zones = [_]struct { lo: f32, hi: f32, col: [4]f32 }{
        .{ .lo = 0, .hi = dbNorm(meter_yellow_db), .col = theme.audio },
        .{ .lo = dbNorm(meter_yellow_db), .hi = dbNorm(meter_red_db), .col = theme.rhythm },
        .{ .lo = dbNorm(meter_red_db), .hi = 1, .col = theme.danger },
    };
    for (zones) |zone| {
        if (norm <= zone.lo) break;
        draw_list.pushClipRect(.{ .pmin = .{ x + w * zone.lo, y }, .pmax = .{ x + w * zone.hi, y + h }, .intersect_with_current = true });
        pill(draw_list, x, x + w * norm, y, h, zone.col);
        draw_list.popClipRect();
    }
}

/// Phase-correlation bar: a horizontal track with a zero-centered fill
/// running toward the left edge for negative (out-of-phase) values and
/// toward the right edge for positive (in-phase) ones - shared by the
/// transport's master PHASE readout, the same way `meterBar` is shared for
/// LEVEL. `value` is -1..1, see `dsp/meter.zig`'s `StereoCorrelation`.
/// Same red/yellow/green thresholds a hardware phase scope uses: fully
/// in-phase and mildly-so both read as safe, only the cancellation-risk
/// half reads as danger. Shared between the bar's fill and the numeric
/// readout beside it so the two never disagree about what "bad" means.
pub fn correlationColor(value: f32) [4]f32 {
    const theme = &gui_style.palette;
    return if (value >= 0.0) theme.audio else if (value >= -0.5) theme.rhythm else theme.danger;
}

pub fn correlationBar(draw_list: zgui.DrawList, origin: [2]f32, value: f32, w: f32, h: f32) void {
    const v = std.math.clamp(value, -1.0, 1.0);
    bar(draw_list, origin[0], origin[1], w, h, 0.5, 0.5 + 0.5 * v, correlationColor(v));
    centreTick(draw_list, origin[0], origin[1], w, h);
}

/// Marks the zero of a bipolar bar, standing proud of it so it still shows
/// under a full fill.
pub fn centreTick(draw_list: zgui.DrawList, x: f32, y: f32, w: f32, h: f32) void {
    const mid = x + w * 0.5;
    draw_list.addLine(.{ .p1 = .{ mid, y - 2 }, .p2 = .{ mid, y + h + 2 }, .col = gui_style.color(gui_style.palette.line), .thickness = 1 });
}
