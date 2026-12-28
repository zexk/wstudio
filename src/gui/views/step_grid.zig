const std = @import("std");
const zgui = @import("zgui");
const style = @import("../style.zig");
const widgets = @import("../widgets.zig");
const plot = @import("../plot.zig");
const shared_step_grid = @import("../../ui/editors/step_grid.zig");
const history = @import("../../ui/history.zig");

const color = style.color;
const theme = &style.palette;

pub const Kind = enum { drum, slicer };

const GutterAction = enum { select, audition, edit };

fn gutterAction(right: bool, double: bool) GutterAction {
    if (right) return .audition;
    if (double) return .edit;
    return .select;
}

test "step grid gutter mouse bindings select audition and edit rows" {
    try std.testing.expectEqual(GutterAction.select, gutterAction(false, false));
    try std.testing.expectEqual(GutterAction.audition, gutterAction(true, false));
    try std.testing.expectEqual(GutterAction.edit, gutterAction(false, true));
}

/// Shortest a grid row is allowed to get; also what decides how many banks
/// a panel can show at once (see `draw`'s `banks_fit`).
const min_row_h: f32 = 32;
const min_cell_w: f32 = 18;
const ruler_h: f32 = 27;
/// One full bank of rows and its ruler, without the toolbar.
pub const bank_h: f32 = min_row_h * shared_step_grid.rows_per_bank + ruler_h;

const CellRange = struct { first: usize, count: usize };

fn retrigBand(height: f32, marked: bool) [2]f32 {
    // Keep ticks below a condition dot or accent, even on quiet hits.
    const top = if (marked) @min(9, height - 1) else 2;
    return .{ top, @min(top + 4, height) };
}

test "GUI step grid separates retrigger ticks from the corner marks" {
    try std.testing.expectEqual([2]f32{ 2, 6 }, retrigBand(8, false));
    try std.testing.expectEqual([2]f32{ 7, 8 }, retrigBand(8, true));
    try std.testing.expectEqual([2]f32{ 9, 13 }, retrigBand(26, true));
}

fn labelInset(height: f32, text_h: f32) f32 {
    return @max(0, @round((height - text_h) * 0.5));
}

test "GUI step grid centres row labels at both bank heights" {
    try std.testing.expectEqual(5, labelInset(ruler_h, 17));
    try std.testing.expectEqual(8, labelInset(min_row_h, 17));
    try std.testing.expectEqual(16, labelInset(49.75, 17));
    try std.testing.expectEqual(17, labelInset(54, 20));
}

fn rulerLabelEnd(x: f32, label_w: f32, clear_from: f32, grid_right: f32) ?f32 {
    const end = x + label_w + 10;
    return if (x >= clear_from and end <= grid_right) end else null;
}

test "GUI step grid leaves room for three-digit bars and skips a clipped final label" {
    const end = rulerLabelEnd(148, 24, 148, 944).?;
    try std.testing.expectEqual(null, rulerLabelEnd(166, 24, end, 944));
    try std.testing.expectEqual(218, rulerLabelEnd(184, 24, end, 944).?);
    try std.testing.expectEqual(null, rulerLabelEnd(926, 24, end, 944));
    try std.testing.expectEqual(944, rulerLabelEnd(926, 8, end, 944).?);
}

// Page in whole banks, as in the TUI. A loaded sample with no cuts has
// no rows yet, so it has no ruler or painting targets either.
fn visibleRowRange(total: usize, cursor: usize, height: f32) ?CellRange {
    if (total == 0) return null;
    const bank_height = min_row_h * shared_step_grid.rows_per_bank;
    const banks: usize = @intFromFloat(@max(1, @floor((height - ruler_h) / bank_height)));
    const first = shared_step_grid.bankWindow(cursor, banks);
    return .{ .first = first, .count = @min(total - first, banks * shared_step_grid.rows_per_bank) };
}

test "GUI step grid has no bank until the first cut and keeps partial banks visible" {
    try std.testing.expectEqual(null, visibleRowRange(0, 0, bank_h));
    try std.testing.expectEqualDeep(CellRange{ .first = 0, .count = 1 }, visibleRowRange(1, 0, bank_h).?);
    try std.testing.expectEqualDeep(CellRange{ .first = 8, .count = 2 }, visibleRowRange(10, 9, bank_h).?);
    try std.testing.expectEqualDeep(CellRange{ .first = 0, .count = 10 }, visibleRowRange(10, 9, 2 * bank_h).?);
}

fn loopBoundary(len: usize, first_tick: usize, last_tick: usize, tick_w: f32) ?f32 {
    if (len >= last_tick) return null;
    return @as(f32, @floatFromInt(len -| first_tick)) * tick_w;
}

test "GUI step grid shades parked ticks without rounding short loops down to the snap" {
    // Eight ticks per cell at the default grid.
    try std.testing.expectEqual(10, loopBoundary(5, 0, 128, 2).?);
    try std.testing.expectEqual(12, loopBoundary(62, 56, 128, 2).?);
    try std.testing.expectEqual(0, loopBoundary(8, 56, 128, 2).?);
    try std.testing.expectEqual(null, loopBoundary(128, 56, 128, 2));
}

fn visibleCellRange(total: usize, cursor: usize, capacity: usize) CellRange {
    const count = @min(total, @max(capacity, 1));
    const first = @min(cursor / count * count, total - count);
    return .{ .first = first, .count = count };
}

test "long GUI step grids page around cursor" {
    try std.testing.expectEqualDeep(CellRange{ .first = 0, .count = 16 }, visibleCellRange(16, 15, 32));
    try std.testing.expectEqualDeep(CellRange{ .first = 32, .count = 32 }, visibleCellRange(100, 47, 32));
    try std.testing.expectEqualDeep(CellRange{ .first = 68, .count = 32 }, visibleCellRange(100, 99, 32));
}

const HitSpan = struct {
    left: f32,
    right: f32,

    fn init(x: f32, width: f32, tick_w: f32, micro: i8) HitSpan {
        const shift = tick_w * @as(f32, @floatFromInt(micro)) / 100;
        return .{ .left = x + shift, .right = x + shift + width };
    }

    fn contains(self: HitSpan, x: f32) bool {
        return x >= self.left and x < self.right;
    }

    fn resizeEdge(self: HitSpan, x: f32, grid_right: f32) bool {
        return self.right <= grid_right and x >= self.right - @min(7, (self.right - self.left) * 0.3);
    }
};

test "GUI step grid picks the shifted hit and its visible resize edge" {
    const late = HitSpan.init(100, 20, 20, 50);
    try std.testing.expect(!late.contains(105));
    try std.testing.expect(late.contains(125));
    try std.testing.expect(!late.contains(130));
    try std.testing.expect(late.resizeEdge(125, 150));
    try std.testing.expect(!late.resizeEdge(125, 127));
    const early = HitSpan.init(100, 40, 20, -50);
    try std.testing.expect(early.contains(90));
    try std.testing.expect(!early.contains(132));
    try std.testing.expect(!early.resizeEdge(120, 150));
    try std.testing.expect(early.resizeEdge(128, 150));
}

fn recordEdit(comptime kind: Kind, app: anytype) void {
    if (kind == .drum)
        history.recordDrum(&app.core, app.core.drum_track)
    else
        history.recordSlicer(&app.core, app.core.slicer_track);
}

pub fn draw(
    comptime kind: Kind,
    app: anytype,
    instrument: anytype,
    total_rows: usize,
    step_count_raw: anytype,
    stride_raw: anytype,
    play_step: ?usize,
    cursor: anytype,
    visual_anchor: anytype,
    /// The selection's row anchor - null means linewise (`V`, every row).
    /// See editors/step_grid.zig's rowRange.
    visual_row_anchor: ?u8,
    /// True while the visual selection is in its edit sub-mode (`enter`) -
    /// tints the selection overlay like the piano roll's own edit-mode tint
    /// (gui/views/piano.zig) so entering it isn't silent here either.
    visual_edit: bool,
    /// Which state a click-and-hold paints every newly-entered cell to
    /// (mirrors the TUI's `app.drum_paint_state`/`slicer_paint_state`, and
    /// is in fact the very same field - both frontends share `ui/app.zig`'s
    /// `App`). Null between drags.
    paint_state: *?bool,
) void {
    const stride: usize = @max(1, stride_raw);
    const storage_step_count: usize = @max(1, step_count_raw);
    const total_cells: usize = @max(1, (storage_step_count + stride - 1) / stride);
    const cursor_row = @min(@as(usize, cursor[0]), total_rows -| 1);
    var gutter_w: f32 = 132;
    if (kind == .drum) {
        const margin = zgui.calcTextSize("00    C0", .{})[0] + 18;
        for (&instrument.pads) |*pad| {
            if (pad.*) |*s| gutter_w = @max(gutter_w, margin + zgui.calcTextSize(s.clipName(), .{})[0]);
        }
    }
    const snap = if (kind == .drum) app.core.drum_grid else app.core.slicer_grid;
    widgets.noteGridControls(&app.core, snap.label(), false);
    if (total_rows != 0) {
        zgui.sameLine(.{ .spacing = 16 });
        widgets.hoverHelp("Drag to draw or move, drag an edge to resize, shift-drag to paint, right-click to erase");
    }
    const available = zgui.getContentRegionAvail();
    const bank = visibleRowRange(total_rows, cursor_row, available[1]) orelse {
        paint_state.* = null;
        app.core.grid_note_drag = null;
        return;
    };
    const row_start = bank.first;
    const row_end = row_start + bank.count;
    const row_h = std.math.clamp((available[1] - ruler_h) / @as(f32, @floatFromInt(bank.count)), min_row_h, if (kind == .drum) 54 else 44);
    const canvas_w = @max(360, available[0]);
    const canvas_h = ruler_h + row_h * @as(f32, @floatFromInt(bank.count));
    const origin = zgui.getCursorScreenPos();
    const id = if (kind == .drum) "drum-grid-canvas" else "slicer-grid-canvas";
    _ = zgui.invisibleButton(id, .{ .w = canvas_w, .h = canvas_h, .flags = .{ .mouse_button_left = true, .mouse_button_right = true } });
    const activated = zgui.isItemActivated();
    const active = zgui.isItemActive();
    const hovered = zgui.isItemHovered(.{});
    const mouse = zgui.getMousePos();
    const draw_list = zgui.getWindowDrawList();
    const grid_x = origin[0] + gutter_w;
    const grid_y = origin[1] + ruler_h;
    const grid_w = canvas_w - gutter_w;
    const absolute_cursor_cell = @min(@as(usize, cursor[1]) / stride, total_cells - 1);
    const range = visibleCellRange(total_cells, absolute_cursor_cell, @intFromFloat(@max(1, @floor(grid_w / min_cell_w))));
    const first_cell = range.first;
    const step_count = range.count;
    const first_tick = first_cell * stride;
    const last_tick = @min(storage_step_count, (first_cell + step_count) * stride);
    const cell_w = grid_w / @as(f32, @floatFromInt(step_count));
    const steps_per_beat: usize = @max(@as(usize, instrument.steps_per_beat) / stride, 1);
    const bar_units = steps_per_beat * @as(usize, @max(app.core.session.project.beats_per_bar, 1)) * 4;
    const meter_denominator: usize = @max(app.core.session.project.meter_denominator, 1);
    const cursor_step = absolute_cursor_cell - first_cell;
    const accent = if (kind == .drum) theme.rhythm else theme.audio;
    const tick_w = cell_w / @as(f32, @floatFromInt(stride));
    const vel_full = @TypeOf(instrument.*).vel_full;

    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + canvas_w, origin[1] + canvas_h }, .col = color(theme.bg0) });
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + canvas_w, grid_y }, .col = color(theme.bg2) });
    draw_list.addRectFilled(.{
        .pmin = .{ grid_x + @as(f32, @floatFromInt(cursor_step)) * cell_w, origin[1] },
        .pmax = .{ grid_x + @as(f32, @floatFromInt(cursor_step + 1)) * cell_w, grid_y },
        .col = color(.{ accent[0], accent[1], accent[2], 0.18 }),
    });
    const text_h = zgui.getTextLineHeight();
    const header_y = origin[1] + labelInset(ruler_h, text_h);
    const label_inset = labelInset(row_h, text_h);
    draw_list.addText(.{ origin[0] + 9, header_y }, color(theme.fg2), "{s} {d}-{d}  /  {d}", .{
        if (kind == .drum) "PADS" else "SLICES",
        row_start + 1,
        row_end,
        total_rows,
    });
    for (row_start..row_end, 0..) |row, display_row| {
        const y = grid_y + @as(f32, @floatFromInt(display_row)) * row_h;
        const selected = row == cursor_row;
        const over = hovered and mouse[0] < grid_x and mouse[1] >= y and mouse[1] < y + row_h;
        if (over) zgui.setMouseCursor(.hand);
        const gutter_bg = if (selected) theme.bg4 else if (over) theme.bg3 else if (row % 2 == 0) theme.bg2 else theme.bg1;
        draw_list.addRectFilled(.{ .pmin = .{ origin[0], y }, .pmax = .{ grid_x, y + row_h }, .col = color(gutter_bg) });
        draw_list.addRectFilled(.{ .pmin = .{ grid_x, y }, .pmax = .{ origin[0] + canvas_w, y + row_h }, .col = color(if (row % 2 == 0) theme.bg1 else theme.bg0) });
        if (selected) draw_list.addRectFilled(.{ .pmin = .{ origin[0], y + 4 }, .pmax = .{ origin[0] + 4, y + row_h - 4 }, .col = color(accent), .rounding = style.item_rounding });
        // A slice that is sounding right now lights its whole row, so the
        // grid says which chop you are hearing and not only which step the
        // playhead is on (dsp/slicer.zig's `slicePlaying`).
        if (kind == .slicer and instrument.slicePlaying(@intCast(row))) {
            draw_list.addRectFilled(.{
                .pmin = .{ origin[0], y },
                .pmax = .{ origin[0] + canvas_w, y + row_h },
                .col = color(.{ theme.danger[0], theme.danger[1], theme.danger[2], 0.16 }),
            });
        }
        const label_pos = [2]f32{ origin[0] + 9, y + label_inset };
        const label_color = color(if (selected or over) theme.fg0 else theme.fg1);
        if (kind == .drum) {
            const choke = instrument.choke_group[row];
            if (instrument.pads[row]) |*sample|
                draw_list.addText(label_pos, label_color, "{d:0>2}  {s}  C{d}", .{ row + 1, sample.clipName(), choke })
            else
                draw_list.addText(label_pos, color(if (selected or over) theme.fg1 else theme.fg2), "{d:0>2}  empty pad", .{row + 1});
        } else {
            const slice = instrument.slices[row];
            draw_list.addText(label_pos, label_color, "{d:0>2}  {d:.2}s  C{d}", .{ row + 1, slice.seconds(slice.start_norm, instrument.sample_rate), instrument.choke_group[row] });
        }
        draw_list.addLine(.{ .p1 = .{ origin[0], y + row_h }, .p2 = .{ origin[0] + canvas_w, y + row_h }, .col = color(theme.line), .thickness = 1 });
    }

    for (0..step_count) |step| {
        const beat = (first_cell + step) / steps_per_beat;
        if (beat % 2 == 0) continue;
        const x = grid_x + @as(f32, @floatFromInt(step)) * cell_w;
        draw_list.addRectFilled(.{
            .pmin = .{ x, grid_y },
            .pmax = .{ x + cell_w, origin[1] + canvas_h },
            .col = color(.{ theme.fg0[0], theme.fg0[1], theme.fg0[2], 0.018 }),
        });
    }

    if (visual_anchor) |anchor_raw| {
        const anchor = @min(@as(usize, anchor_raw) / stride, total_cells - 1);
        const absolute_lo = @min(anchor, absolute_cursor_cell);
        const absolute_hi = @max(anchor, absolute_cursor_cell);
        const lo = @min(step_count, @max(first_cell, absolute_lo) - first_cell);
        const hi = @min(first_cell + step_count, absolute_hi + 1) -| first_cell;
        const x1 = grid_x + @as(f32, @floatFromInt(lo)) * cell_w;
        const x2 = grid_x + @as(f32, @floatFromInt(hi)) * cell_w;
        // The row axis: `v` (blockwise) bounds it to the anchored band, `V`
        // (linewise) leaves the anchor null and the rectangle spans the whole
        // visible page. Clamped to the paged window so a band scrolled out of
        // view doesn't paint over rows that aren't in it.
        const rows = shared_step_grid.rowRange(u8, visual_row_anchor, @as(u8, @intCast(cursor_row)), total_rows);
        const y1 = grid_y + @as(f32, @floatFromInt(@max(rows.lo, row_start) -| row_start)) * row_h;
        const y2 = grid_y + @as(f32, @floatFromInt(@min(rows.hi + 1, row_end) -| row_start)) * row_h;
        if (y2 > y1) {
            const sel_c = if (visual_edit) theme.modulation else theme.rhythm;
            draw_list.addRectFilled(.{
                .pmin = .{ x1, y1 },
                .pmax = .{ x2, y2 },
                .col = color(.{ sel_c[0], sel_c[1], sel_c[2], 0.12 }),
            });
            draw_list.addRect(.{
                .pmin = .{ x1 + 1, y1 + 1 },
                .pmax = .{ x2 - 1, y2 - 1 },
                .col = color(.{ sel_c[0], sel_c[1], sel_c[2], 0.55 }),
                .thickness = 1,
            });
        }
    }

    // On short bars every cell can start a bar. Keep all grid lines but
    // reserve enough space in the ruler for the widest number on the page.
    const grid_right = origin[0] + canvas_w;
    const last_bar = (first_cell + step_count - 1) * meter_denominator / bar_units + 1;
    var label_buf: [24]u8 = undefined;
    const label_w = zgui.calcTextSize(std.fmt.bufPrint(&label_buf, "{d}", .{last_bar}) catch unreachable, .{})[0];
    var clear_from = grid_x;
    for (0..step_count + 1) |step| {
        const x = grid_x + @as(f32, @floatFromInt(step)) * cell_w;
        const absolute_step = first_cell + step;
        const on_beat = absolute_step % steps_per_beat == 0;
        const position_units = absolute_step * meter_denominator;
        const on_bar = position_units % bar_units == 0;
        const label_end = if (on_bar and step < step_count) rulerLabelEnd(x, label_w, clear_from, grid_right) else null;
        const tick = label_end != null or (on_beat and x >= clear_from);
        draw_list.addLine(.{ .p1 = .{ x, if (tick) origin[1] else grid_y }, .p2 = .{ x, origin[1] + canvas_h }, .col = color(if (on_bar) theme.fg3 else if (on_beat) theme.bg5 else theme.line_soft), .thickness = if (on_bar) 2 else if (on_beat) 1.5 else 1 });
        if (label_end) |end| {
            draw_list.addText(.{ x + 5, header_y }, color(theme.fg2), "{d}", .{position_units / bar_units + 1});
            clear_from = end;
        }
    }

    if (play_step) |step| {
        const play_cell = step / stride;
        if (play_cell >= first_cell and play_cell < first_cell + step_count) {
            const x = grid_x + @as(f32, @floatFromInt(play_cell - first_cell)) * cell_w;
            draw_list.addRectFilled(.{ .pmin = .{ x, origin[1] }, .pmax = .{ x + cell_w, grid_y }, .col = color(.{ theme.danger[0], theme.danger[1], theme.danger[2], 0.28 }) });
            plot.timeHead(draw_list, x, origin[1], origin[1] + canvas_h);
        }
    }

    // Pick the same shifted rectangles we draw. Where two hits overlap the
    // last one drawn is on top. Never paint a shifted note into the gutter.
    var hovered_head: ?u16 = null;
    var hovered_edge = false;
    const regular_fill = if (kind == .drum) theme.focus else theme.audio;
    const accent_fill = if (kind == .drum) theme.rhythm else theme.modulation;
    const regular_ink = style.legibleOn(regular_fill);
    const accent_ink = style.legibleOn(accent_fill);
    draw_list.pushClipRect(.{ .pmin = .{ grid_x, grid_y }, .pmax = .{ grid_right, origin[1] + canvas_h }, .intersect_with_current = true });
    for (row_start..row_end, 0..) |row, display_row| {
        const notes = instrument.midi[row];
        const from = shared_step_grid.covering(notes, first_tick) orelse first_tick;
        for (from..last_tick) |step| {
            const tick: u16 = @intCast(step);
            if (!instrument.stepActive(@intCast(row), tick)) continue;
            const vel = instrument.stepVel(@intCast(row), tick);
            const velocity = @as(f32, @floatFromInt(vel)) / 127.0;
            const width = @as(f32, @floatFromInt(notes[step].?.duration_steps)) * tick_w;
            const x = grid_x + (@as(f32, @floatFromInt(step)) - @as(f32, @floatFromInt(first_tick))) * tick_w;
            const hit = HitSpan.init(x, width, tick_w, instrument.stepMicro(@intCast(row), tick));
            const y = grid_y + @as(f32, @floatFromInt(display_row)) * row_h;
            const inset = @min(3, width * 0.15);
            const height = 8 + velocity * (row_h - 13);
            // Top of the same five bands the TUI grids print a glyph for,
            // so an "accented" hit means the same velocity in both.
            const accented = shared_step_grid.velocityBand(vel) == .accent;
            const hit_color = if (accented) accent_fill else regular_fill;
            const ink = if (accented) accent_ink else regular_ink;
            const pmin = [2]f32{ hit.left + inset, y + row_h - height - 3 };
            const pmax = [2]f32{ hit.right - inset, y + row_h - 3 };
            draw_list.addRectFilled(.{ .pmin = pmin, .pmax = pmax, .col = color(.{ hit_color[0], hit_color[1], hit_color[2], 0.62 + velocity * 0.38 }), .rounding = @min(3, width * 0.12) });
            draw_list.addLine(.{ .p1 = .{ pmin[0] + 1, pmin[1] + 1 }, .p2 = .{ pmax[0] - 1, pmin[1] + 1 }, .col = color(.{ theme.fg0[0], theme.fg0[1], theme.fg0[2], 0.38 }), .thickness = 1 });
            if (hovered and mouse[0] >= grid_x and hit.contains(mouse[0]) and mouse[1] >= y and mouse[1] < y + row_h) {
                hovered_head = tick;
                hovered_edge = hit.resizeEdge(mouse[0], grid_right);
                if (width >= 14 and hit.right <= grid_right)
                    draw_list.addLine(.{ .p1 = .{ pmax[0] - 2, pmin[1] + 2 }, .p2 = .{ pmax[0] - 2, pmax[1] - 2 }, .col = color(theme.bg0), .thickness = 2 });
            }
            const triangle = accented and width >= 14;
            const conditional = width >= 12 and (instrument.stepProb(@intCast(row), tick) != 100 or
                instrument.stepCond(@intCast(row), tick) != .always);
            if (triangle) {
                const left = if (conditional) @max(pmax[0] - 7, pmin[0] + 6) else pmax[0] - 7;
                draw_list.addTriangleFilled(.{
                    .p1 = .{ left, pmin[1] + 2 },
                    .p2 = .{ pmax[0] - 2, pmin[1] + 2 },
                    .p3 = .{ pmax[0] - 2, pmin[1] + 7 },
                    .col = color(ink),
                });
            }
            // A conditional step (chance or a trig condition) gets a dot in
            // its top-left, opposite the accent triangle so a step can show
            // both. Which condition is on the status line.
            if (conditional) {
                const centre = [2]f32{ pmin[0] + 3.5, pmin[1] + 4 };
                draw_list.addCircleFilled(.{ .p = centre, .r = 2.5, .col = color(ink) });
                draw_list.addCircleFilled(.{ .p = centre, .r = 1.5, .col = color(theme.danger) });
            }
            // A roll draws its hits as ticks along the top edge, so the
            // count reads without selecting the step.
            const hits = instrument.stepRetrig(@intCast(row), tick);
            if (hits >= 2 and width >= 8) {
                const span = pmax[0] - pmin[0];
                const band = retrigBand(height, triangle or conditional);
                for (0..@min(hits, 8)) |h| {
                    const tx = pmin[0] + span * (@as(f32, @floatFromInt(h)) + 0.5) / @as(f32, @floatFromInt(@min(hits, 8)));
                    draw_list.addLine(.{
                        .p1 = .{ tx, pmin[1] + band[0] },
                        .p2 = .{ tx, pmin[1] + band[1] },
                        .col = color(ink),
                        .thickness = 1,
                    });
                }
            }
            // A tuned step gets a bar along its bottom edge, above or below
            // the hit's own baseline depending on the direction - the TUI's
            // paren brackets can only say "tuned", this says which way.
            const semis = instrument.stepTune(@intCast(row), tick);
            if (semis != 0) {
                const mark_y = if (semis > 0) pmin[1] - 3 else pmax[1] + 1;
                draw_list.addRectFilled(.{
                    .pmin = .{ pmin[0], mark_y },
                    .pmax = .{ pmax[0], mark_y + 2 },
                    .col = color(theme.modulation),
                });
            }
        }
    }

    draw_list.popClipRect();

    // Drawn after the hits, not before: a row that loops on its own shorter
    // length keeps its parked steps editable, but they never fire, so the
    // shade has to sit over them (`DrumMachine.pad_len`/`Slicer.slice_len` -
    // each machine names its own accessor for its own row).
    for (row_start..row_end, 0..) |row, display_row| {
        const len = if (kind == .drum)
            instrument.padSteps(@intCast(row), @intCast(storage_step_count))
        else
            instrument.sliceSteps(@intCast(row), @intCast(storage_step_count));
        const x = grid_x + (loopBoundary(len, first_tick, last_tick, tick_w) orelse continue);
        const y = grid_y + @as(f32, @floatFromInt(display_row)) * row_h;
        draw_list.addRectFilled(.{
            .pmin = .{ x, y },
            .pmax = .{ grid_x + @as(f32, @floatFromInt(step_count)) * cell_w, y + row_h },
            .col = color(.{ theme.bg0[0], theme.bg0[1], theme.bg0[2], 0.74 }),
        });
        draw_list.addLine(.{
            .p1 = .{ x, y },
            .p2 = .{ x, y + row_h },
            .col = color(theme.rhythm),
            .thickness = 2,
        });
    }

    {
        const display_row = cursor_row - row_start;
        const x = grid_x + @as(f32, @floatFromInt(cursor_step)) * cell_w;
        const y = grid_y + @as(f32, @floatFromInt(display_row)) * row_h;
        draw_list.addRectFilled(.{
            .pmin = .{ x + 1, y + 1 },
            .pmax = .{ x + cell_w - 1, y + row_h - 1 },
            .col = color(.{ theme.focus[0], theme.focus[1], theme.focus[2], 0.18 }),
        });
        widgets.focusRect(draw_list, .{ x + 1, y + 1 }, .{ x + cell_w - 1, y + row_h - 1 }, 0, theme.focus);
    }

    if (hovered and mouse[1] >= grid_y) {
        // Clamp to the rows actually on this page - the last page can be
        // partial, and a click below it must not edit an invisible row.
        const display_row = @min(row_end - row_start - 1, @as(usize, @intFromFloat((mouse[1] - grid_y) / row_h)));
        const row = row_start + display_row;

        if (mouse[0] < grid_x) {
            if (activated) {
                cursor.* = .{ @intCast(row), cursor[1] };
                switch (gutterAction(zgui.isMouseClicked(.right), zgui.isMouseDoubleClicked(.left))) {
                    .select => {},
                    .audition => app.core.handleKey(.{ .char = 'a' }, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds),
                    .edit => app.core.handleKey(.{ .char = 'e' }, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds),
                }
            }
        } else {
            const display_step = @min(step_count - 1, @as(usize, @intFromFloat((mouse[0] - grid_x) / cell_w)));
            const step = first_cell + display_step;
            const x = grid_x + @as(f32, @floatFromInt(display_step)) * cell_w;
            const y = grid_y + @as(f32, @floatFromInt(display_row)) * row_h;
            draw_list.addRect(.{ .pmin = .{ x + 1, y + 1 }, .pmax = .{ x + cell_w - 1, y + row_h - 1 }, .col = color(theme.fg3), .thickness = 1 });
            const step_t: u16 = @intCast(step * stride);

            const lane: u8 = @intCast(row);
            const head = hovered_head;
            const resize = hovered_edge or zgui.isKeyDown(.mod_ctrl);
            if (head != null and resize) zgui.setMouseCursor(.resize_ew);
            if (style.wheel_delta != 0 and zgui.isKeyDown(.mod_alt) and head != null) {
                style.wheel_consumed = true;
                cursor.* = .{ lane, head.? };
                // Same three-way split the mouse wheel gets over a step in
                // the TUI (drum.zig/slicer.zig's handleMouse).
                const delta: i32 = if (style.wheel_delta > 0) 1 else -1;
                recordEdit(kind, app);
                if (zgui.isKeyDown(.mod_ctrl))
                    instrument.nudgeStepTune(lane, head.?, delta)
                else if (zgui.isKeyDown(.mod_shift))
                    instrument.nudgeStepVel(lane, head.?, delta)
                else
                    instrument.nudgeStepMicro(lane, head.?, delta);
                app.core.dirty = true;
            }

            if (activated) {
                paint_state.* = null;
                app.core.grid_note_drag = null;
                cursor.* = .{ lane, step_t };
                if (head == null or zgui.isMouseClicked(.right) or zgui.isKeyDown(.mod_shift)) recordEdit(kind, app);
                if (zgui.isMouseClicked(.right)) {
                    paint_state.* = false;
                } else if (zgui.isKeyDown(.mod_shift)) {
                    paint_state.* = true;
                } else if (head) |h| {
                    cursor.* = .{ lane, h };
                    app.core.grid_note_drag = .{ .lane = lane, .start = h, .undo_pending = true, .move_offset = if (resize) null else @as(i32, step_t) - h };
                } else {
                    shared_step_grid.drawNote(instrument, lane, step_t, stride_raw, vel_full);
                    app.core.grid_note_drag = .{ .lane = lane, .start = step_t };
                }
            }
            if (active) {
                if (paint_state.*) |on| {
                    cursor.* = .{ lane, step_t };
                    if (on) {
                        shared_step_grid.drawNote(instrument, lane, step_t, stride_raw, vel_full);
                    } else if (head) |h| instrument.toggleStep(lane, h);
                } else if (app.core.grid_note_drag) |*drag| {
                    const delta = zgui.getMouseDragDelta(.left, .{});
                    if (delta[0] != 0 or delta[1] != 0) {
                        if (drag.undo_pending) {
                            recordEdit(kind, app);
                            drag.undo_pending = false;
                        }
                        drag.update(instrument, lane, step_t, stride_raw);
                        cursor.* = .{ drag.lane, drag.start };
                    }
                }
            }
        }
    }
    if (!active) {
        paint_state.* = null;
        app.core.grid_note_drag = null;
    }
}
