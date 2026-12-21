//! The one look every graph shares: a dark well, a faint grid, a curve with a
//! fill that fades toward its baseline, ringed handles and a live playhead
//! marker. Widgets and views draw their own data and go through these for
//! everything visual, so an envelope, an LFO and a transfer curve read as
//! one family.

const std = @import("std");
const zgui = @import("zgui");
const style = @import("style.zig");

const color = style.color;
const theme = &style.palette;

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    /// `tx` runs left to right, `ty` bottom to top, both 0..1.
    pub fn at(r: Rect, tx: f32, ty: f32) [2]f32 {
        return .{ r.x + tx * r.w, r.y + (1 - ty) * r.h };
    }

    pub fn bottom(r: Rect) f32 {
        return r.y + r.h;
    }

    pub fn inset(r: Rect, dx: f32, dy: f32) Rect {
        return .{ .x = r.x + dx, .y = r.y + dy, .w = @max(0, r.w - 2 * dx), .h = @max(0, r.h - 2 * dy) };
    }
};

/// Room kept between the well's edge and the data, so a handle or the
/// stroke at the top or bottom of the range is never cut by the corner.
pub const pad: f32 = 10;

const fill_alpha_curve: f32 = 0.30;
const fill_alpha_base: f32 = 0.02;
const stroke_w: f32 = 2;
pub const handle_r: f32 = 5;
// A waveform is denser than a curve, so it keeps more body and a thinner
// edge to stay readable at clip-preview size.
const wave_alpha_edge: f32 = 0.55;
const wave_alpha_centre: f32 = 0.12;
const wave_stroke_w: f32 = 1.25;

/// Paints the well and returns the area inside its padding, where the data
/// goes.
pub fn well(draw_list: zgui.DrawList, outer: Rect) Rect {
    draw_list.addRectFilled(.{
        .pmin = .{ outer.x, outer.y },
        .pmax = .{ outer.x + outer.w, outer.bottom() },
        .col = color(theme.bg0),
        .rounding = style.panel_rounding,
    });
    return outer.inset(pad, pad);
}

/// Evenly spaced lines inside `r`, its edges left out.
pub fn grid(draw_list: zgui.DrawList, r: Rect, x_divisions: u8, y_divisions: u8) void {
    for (1..x_divisions) |i| vline(draw_list, r, @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(x_divisions)));
    for (1..y_divisions) |i| hline(draw_list, r, @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(y_divisions)));
}

pub fn vline(draw_list: zgui.DrawList, r: Rect, tx: f32) void {
    const x = @round(r.x + tx * r.w) + 0.5;
    draw_list.addLine(.{ .p1 = .{ x, r.y }, .p2 = .{ x, r.bottom() }, .col = color(theme.line_soft), .thickness = 1 });
}

pub fn hline(draw_list: zgui.DrawList, r: Rect, ty: f32) void {
    const y = @round(r.y + (1 - ty) * r.h) + 0.5;
    draw_list.addLine(.{ .p1 = .{ r.x, y }, .p2 = .{ r.x + r.w, y }, .col = color(theme.line_soft), .thickness = 1 });
}

/// The zero line of a bipolar plot, a step stronger than the grid.
pub fn axis(draw_list: zgui.DrawList, r: Rect, ty: f32) void {
    const y = @round(r.y + (1 - ty) * r.h) + 0.5;
    draw_list.addLine(.{ .p1 = .{ r.x, y }, .p2 = .{ r.x + r.w, y }, .col = color(theme.line), .thickness = 1 });
}

/// Small caption text at `p`, right-aligned to it when `right`.
pub fn caption(draw_list: zgui.DrawList, p: [2]f32, text: []const u8, right: bool) void {
    const x = if (right) p[0] - zgui.calcTextSize(text, .{})[0] else p[0];
    draw_list.addText(.{ x, p[1] }, color(theme.fg3), "{s}", .{text});
}

/// A curve fed point by point, left to right: fills toward `base_y` as it
/// goes and strokes the whole run at `end`, so the line joins are mitred
/// rather than drawn as separate segments.
pub const Trace = struct {
    draw_list: zgui.DrawList,
    accent: [4]f32,
    /// Where the fill fades to; null draws the line alone.
    base_y: ?f32,
    last: ?[2]f32 = null,

    pub fn begin(draw_list: zgui.DrawList, accent: [4]f32, base_y: ?f32) Trace {
        draw_list.pathClear();
        return .{ .draw_list = draw_list, .accent = accent, .base_y = base_y };
    }

    pub fn to(self: *Trace, p: [2]f32) void {
        if (self.last) |a| if (self.base_y) |base| self.fill(a, p, base);
        self.draw_list.pathLineTo(p);
        self.last = p;
    }

    pub fn end(self: *Trace) void {
        self.draw_list.pathStroke(.{ .col = color(self.accent), .thickness = stroke_w });
    }

    /// One pixel column at a time, each a vertical gradient from the curve
    /// to the baseline: ImGui has no gradient fill for an arbitrary shape.
    fn fill(self: *Trace, a: [2]f32, b: [2]f32, base: f32) void {
        const dx = b[0] - a[0];
        if (dx < 0.5) return;
        const columns: usize = @intFromFloat(@ceil(dx));
        const strong = color(withAlpha(self.accent, fill_alpha_curve));
        const faint = color(withAlpha(self.accent, fill_alpha_base));
        for (0..columns) |i| {
            const t0 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(columns));
            const t1 = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(columns));
            const y = a[1] + (b[1] - a[1]) * (t0 + t1) * 0.5;
            const above = y < base;
            const top_col = if (above) strong else faint;
            const bot_col = if (above) faint else strong;
            self.draw_list.addRectFilledMultiColor(.{
                .pmin = .{ a[0] + dx * t0, @min(y, base) },
                .pmax = .{ a[0] + dx * t1, @max(y, base) },
                .col_upr_left = top_col,
                .col_upr_right = top_col,
                .col_bot_right = bot_col,
                .col_bot_left = bot_col,
            });
        }
    }
};

/// A waveform overview in the curve's look, fed one pixel column at a time
/// with its own color, so a region can grade its columns: the peak edge is
/// stroked like a curve, mirrored about `mid`, and the body fades toward
/// the centre line the way a curve's fill fades toward its baseline.
pub const Wave = struct {
    draw_list: zgui.DrawList,
    mid: f32,
    last: ?[2]f32 = null,

    pub fn begin(draw_list: zgui.DrawList, mid: f32) Wave {
        return .{ .draw_list = draw_list, .mid = mid };
    }

    /// `h` is the half height above and below the centre line.
    pub fn column(self: *Wave, x: f32, w: f32, h: f32, col: [4]f32) void {
        const edge = color(withAlpha(col, wave_alpha_edge * col[3]));
        const centre = color(withAlpha(col, wave_alpha_centre * col[3]));
        for ([_]f32{ -1, 1 }) |side| {
            const y = self.mid + side * h;
            self.draw_list.addRectFilledMultiColor(.{
                .pmin = .{ x, @min(y, self.mid) },
                .pmax = .{ x + w, @max(y, self.mid) },
                .col_upr_left = if (side < 0) edge else centre,
                .col_upr_right = if (side < 0) edge else centre,
                .col_bot_right = if (side < 0) centre else edge,
                .col_bot_left = if (side < 0) centre else edge,
            });
        }
        // Each column's edge joins the one before, so a transient draws as
        // a continuous line instead of a dot at either height.
        const from = self.last orelse [2]f32{ x, h };
        for ([_]f32{ -1, 1 }) |side| self.draw_list.addLine(.{
            .p1 = .{ from[0], self.mid + side * from[1] },
            .p2 = .{ x + w, self.mid + side * h },
            .col = color(col),
            .thickness = wave_stroke_w,
        });
        self.last = .{ x + w, h };
    }
};

/// A draggable point: a ring at rest, filled with a halo while hovered or
/// dragged.
pub fn handle(draw_list: zgui.DrawList, p: [2]f32, accent: [4]f32, hot: bool) void {
    if (hot) {
        draw_list.addCircleFilled(.{ .p = p, .r = handle_r + 4, .col = color(withAlpha(accent, 0.22)) });
        draw_list.addCircleFilled(.{ .p = p, .r = handle_r, .col = color(accent) });
    } else {
        draw_list.addCircleFilled(.{ .p = p, .r = handle_r, .col = color(theme.bg0) });
        draw_list.addCircle(.{ .p = p, .r = handle_r, .col = color(accent), .thickness = 2 });
    }
}

/// Where the sound is right now: a guide line down the plot and a lit dot
/// on the curve.
pub fn playhead(draw_list: zgui.DrawList, r: Rect, p: [2]f32, accent: [4]f32) void {
    draw_list.addLine(.{ .p1 = .{ p[0], r.y }, .p2 = .{ p[0], r.bottom() }, .col = color(withAlpha(accent, 0.35)), .thickness = 1 });
    draw_list.addCircleFilled(.{ .p = p, .r = 9, .col = color(withAlpha(accent, 0.18)) });
    draw_list.addCircleFilled(.{ .p = p, .r = 4, .col = color(theme.fg0) });
    draw_list.addCircle(.{ .p = p, .r = 4, .col = color(accent), .thickness = 1.5 });
}

pub fn withAlpha(c: [4]f32, a: f32) [4]f32 {
    return .{ c[0], c[1], c[2], a };
}

/// The `t` at which `shape` (monotonic, 0 to 1 over 0 to 1) reaches `y`,
/// so a level read off the engine can be placed on a bent segment.
pub fn invert(comptime shape: fn (f32, f32) f32, bend: f32, y: f32) f32 {
    var lo: f32 = 0;
    var hi: f32 = 1;
    for (0..20) |_| {
        const mid = (lo + hi) * 0.5;
        if (shape(mid, bend) < y) lo = mid else hi = mid;
    }
    return (lo + hi) * 0.5;
}

test "invert finds where a bent curve reaches a level" {
    const square = struct {
        fn f(t: f32, _: f32) f32 {
            return t * t;
        }
    }.f;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), invert(square, 0, 0.25), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), invert(square, 0, 0), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1), invert(square, 0, 1), 1e-4);
}

/// The transport's position on a timeline (arrangement, piano roll, step
/// grid, automation lane): one line with a head at `top`, identical in
/// every editor that scrolls through time.
pub fn timeHead(draw_list: zgui.DrawList, x: f32, top: f32, bottom: f32) void {
    const col = color(theme.danger);
    draw_list.addLine(.{ .p1 = .{ x, top }, .p2 = .{ x, bottom }, .col = col, .thickness = 2 });
    draw_list.addTriangleFilled(.{ .p1 = .{ x - 5, top }, .p2 = .{ x + 5, top }, .p3 = .{ x, top + 6 }, .col = col });
}

/// One value as a bar (a note's velocity in the controller lane), in the
/// waveform's look: a stroked top edge over a body fading toward `base`.
pub fn valueBar(draw_list: zgui.DrawList, x0: f32, x1: f32, top: f32, base: f32, accent: [4]f32) void {
    const strong = color(withAlpha(accent, wave_alpha_edge * accent[3]));
    const faint = color(withAlpha(accent, wave_alpha_centre * accent[3]));
    draw_list.addRectFilledMultiColor(.{
        .pmin = .{ x0, top },
        .pmax = .{ x1, base },
        .col_upr_left = strong,
        .col_upr_right = strong,
        .col_bot_right = faint,
        .col_bot_left = faint,
    });
    draw_list.addLine(.{ .p1 = .{ x0, top + 1 }, .p2 = .{ x1, top + 1 }, .col = color(accent), .thickness = stroke_w });
}
