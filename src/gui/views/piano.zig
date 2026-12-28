//! Piano roll: scale-aware key gutter, note grid with mouse draw/move/resize,
//! ghost notes from other tracks, and the shared cursor/playhead overlays.

const std = @import("std");
const ws = @import("wstudio");
const piano_ed = @import("../../ui/editors/piano.zig");
const gui_style = @import("../style.zig");
const history = @import("../../ui/history.zig");
const widgets = @import("../widgets.zig");
const plot = @import("../plot.zig");
const zgui = @import("zgui");
const shared_step_grid = @import("../../ui/editors/step_grid.zig");

const color = gui_style.color;
const trackColor = gui_style.trackColor;
const theme = &gui_style.palette;

/// In-flight mouse edit; lives on the GUI App so it survives across frames.
pub const MouseEdit = struct {
    const Kind = enum { move, resize, resize_left };

    /// `resize` drags the note's right edge (its length), `resize_left` the
    /// left one - the start moves while the end stays put, FL's resize-from-
    /// left. `duration_steps` is the live length under a `resize` drag but
    /// stays at the grabbed length under `resize_left`, where `target_step`
    /// carries the new start instead.
    kind: Kind,
    source_pitch: u7,
    source_step: u16,
    source_beat: ?f64 = null,
    dragged: bool = false,
    grab_step_offset: u16 = 0,
    target_pitch: u7,
    target_step: u16,
    duration_steps: u16,
    /// This `resize` is the tail of a draw gesture (FL's click-and-drag to
    /// place a note at the length you drag out), not a grab of an existing
    /// note's edge. Length holds at visible grid-cell width until pointer
    /// leaves that cell.
    from_draw: bool = false,
    draw_stride: u16 = 1,
    /// Shift was held when the drag started: FL's clone-on-drag leaves a
    /// copy of the note behind at the source.
    clone: bool = false,
};

fn noteEditKind(mouse_x: f32, start_x: f32, end_x: f32) MouseEdit.Kind {
    const edge = @min(7, (end_x - start_x) * 0.25);
    if (mouse_x >= end_x - edge) return .resize;
    if (mouse_x <= start_x + edge) return .resize_left;
    return .move;
}

test "GUI piano hover and click share both resize edges and leave a movable centre" {
    try std.testing.expectEqual(MouseEdit.Kind.resize_left, noteEditKind(107, 100, 160));
    try std.testing.expectEqual(MouseEdit.Kind.move, noteEditKind(108, 100, 160));
    try std.testing.expectEqual(MouseEdit.Kind.resize, noteEditKind(153, 100, 160));
    try std.testing.expectEqual(MouseEdit.Kind.resize_left, noteEditKind(102, 100, 108));
    try std.testing.expectEqual(MouseEdit.Kind.move, noteEditKind(104, 100, 108));
    try std.testing.expectEqual(MouseEdit.Kind.resize, noteEditKind(106, 100, 108));
}

/// A short viewport can leave a low scroll position. Keep the last row
/// above or at MIDI 0 so every visible row has a distinct playable pitch.
fn topPitch(scroll_pitch: u7, row_count: usize) u7 {
    return @max(scroll_pitch, @as(u7, @intCast(row_count - 1)));
}

test "GUI piano low notes leave no blank rows that also trigger MIDI zero" {
    try std.testing.expectEqual(14, topPitch(9, 15));
    try std.testing.expectEqual(87, topPitch(0, 88));
    try std.testing.expectEqual(60, topPitch(60, 32));
    try std.testing.expectEqual(127, topPitch(127, 88));
}

fn rowPitch(top_pitch: u7, row: usize) ?u7 {
    const pitch: i32 = @as(i32, top_pitch) - @as(i32, @intCast(@min(row, 1024)));
    if (pitch < 0) return null;
    return @intCast(pitch);
}

test "rowPitch stops at the bottom of the keyboard instead of wrapping" {
    try std.testing.expectEqual(@as(?u7, 60), rowPitch(60, 0));
    try std.testing.expectEqual(@as(?u7, 40), rowPitch(60, 20));
    try std.testing.expectEqual(@as(?u7, 0), rowPitch(60, 60));
    // The crash: a tall view over a low scroll position. Every row past the
    // bottom reports "no pitch" rather than wrapping a u7 round to 127.
    try std.testing.expectEqual(@as(?u7, null), rowPitch(60, 61));
    try std.testing.expectEqual(@as(?u7, null), rowPitch(0, 1));
    try std.testing.expectEqual(@as(?u7, null), rowPitch(19, 36));
    try std.testing.expectEqual(@as(?u7, 0), rowPitch(0, 0));
}

/// A ghost track can be longer than the edited pattern. A rectangle with
/// its right edge behind its left would draw back into the last column.
fn noteRight(x: f32, duration_w: f32, grid_right: f32) ?f32 {
    const right = @min(x + @max(3, duration_w - 2), grid_right - 1);
    return if (right > x + 1) right else null;
}

test "GUI piano only draws the part of a note inside the current pattern" {
    try std.testing.expectEqual(@as(?f32, 118), noteRight(100, 20, 944));
    try std.testing.expectEqual(@as(?f32, 103), noteRight(100, 0.1, 944));
    try std.testing.expectEqual(@as(?f32, 943), noteRight(920, 60, 944));
    try std.testing.expectEqual(@as(?f32, null), noteRight(943, 60, 944));
    try std.testing.expectEqual(@as(?f32, null), noteRight(1143, 60, 944));
}

fn previewNote(source: ws.dsp.pattern.Note, edit: ?MouseEdit, steps_per_beat: usize) ws.dsp.pattern.Note {
    const active = edit orelse return source;
    const spb: f64 = @floatFromInt(steps_per_beat);
    const start = active.source_beat orelse @as(f64, @floatFromInt(active.source_step)) / spb;
    if (source.pitch != active.source_pitch or @abs(source.start_beat - start) > 1e-9) return source;
    if (active.source_beat != null and !active.dragged) return source;
    var note = source;
    switch (active.kind) {
        .move => {
            note.pitch = active.target_pitch;
            note.start_beat += @as(f64, @floatFromInt(@as(i32, active.target_step) - active.source_step)) / spb;
        },
        .resize => note.duration_beat = @as(f64, @floatFromInt(active.duration_steps)) / @as(f64, @floatFromInt(steps_per_beat)),
        .resize_left => {
            const end = source.start_beat + source.duration_beat;
            note.start_beat = @as(f64, @floatFromInt(active.target_step)) / @as(f64, @floatFromInt(steps_per_beat));
            if (note.start_beat >= end) return source;
            note.duration_beat = end - note.start_beat;
        },
    }
    return note;
}

fn drawPitchBendCurve(draw_list: anytype, curve: ws.dsp.pattern.PitchBendCurve, x1: f32, x2: f32, y1: f32, y2: f32, accent: [4]f32, thickness: f32) void {
    if (curve.count == 0 or x2 <= x1 or y2 <= y1) return;
    const sample_count = 24;
    var points: [sample_count + 1][2]f32 = undefined;
    const center = (y1 + y2) * 0.5;
    const amplitude = @max(1.0, (y2 - y1) * 0.5 - 1.0);
    for (&points, 0..) |*point, index| {
        const position = @as(f32, @floatFromInt(index)) / sample_count;
        point.* = .{
            x1 + (x2 - x1) * position,
            center - curve.valueAt(position) / ws.dsp.pattern.pitch_bend_range_semitones * amplitude,
        };
    }
    draw_list.addPolyline(&points, .{ .col = color(accent), .thickness = thickness });
}

fn updateMouseEdit(edit: *MouseEdit, pointer_pitch: u7, pointer_step: usize) void {
    // A draw that has not left its visible grid cell keeps that cell's width.
    if (edit.from_draw) {
        const stride: usize = edit.draw_stride;
        const snapped = pointer_step / stride * stride;
        if (snapped == edit.source_step) return;
        edit.duration_steps = @intCast(@min(std.math.maxInt(u16), @max(stride, snapped + stride -| edit.source_step)));
        return;
    }
    switch (edit.kind) {
        .move => {
            edit.target_pitch = pointer_pitch;
            edit.target_step = @intCast(pointer_step -| edit.grab_step_offset);
        },
        .resize => edit.duration_steps = @intCast(@max(1, pointer_step + 1 -| edit.source_step)),
        // The end is fixed, so the start can never reach or pass it.
        .resize_left => edit.target_step = @intCast(@min(pointer_step, @as(usize, edit.source_step) + edit.duration_steps - 1)),
    }
}

test "mouse note edits preview before commit" {
    const note: ws.dsp.pattern.Note = .{ .pitch = 60, .start_beat = 1, .duration_beat = 0.5 };
    const base: MouseEdit = .{ .kind = .move, .source_pitch = 60, .source_step = 4, .target_pitch = 64, .target_step = 8, .duration_steps = 2 };
    const moved = previewNote(note, base, 4);
    try std.testing.expectEqual(@as(u7, 64), moved.pitch);
    try std.testing.expectEqual(@as(f64, 2), moved.start_beat);
    var resize = base;
    resize.kind = .resize;
    resize.duration_steps = 6;
    try std.testing.expectEqual(@as(f64, 1.5), previewNote(note, resize, 4).duration_beat);

    // A left-edge drag moves the start and keeps the end: [4,6) grabbed at
    // 2 steps long, dragged to step 2, previews as [2,6) - 1 beat long.
    var left = base;
    left.kind = .resize_left;
    left.target_step = 2;
    const shrunk = previewNote(note, left, 4);
    try std.testing.expectEqual(@as(f64, 0.5), shrunk.start_beat);
    try std.testing.expectEqual(@as(f64, 1.0), shrunk.duration_beat);

    // The pointer can never push the start onto or past the fixed end.
    var edit = left;
    updateMouseEdit(&edit, 60, 99);
    try std.testing.expectEqual(@as(u16, 5), edit.target_step);

    var long: MouseEdit = .{ .kind = .resize_left, .source_pitch = 60, .source_step = std.math.maxInt(u16), .target_pitch = 60, .target_step = 0, .duration_steps = std.math.maxInt(u16) };
    updateMouseEdit(&long, 60, std.math.maxInt(u16));
    const long_note: ws.dsp.pattern.Note = .{ .pitch = 60, .start_beat = std.math.maxInt(u16), .duration_beat = std.math.maxInt(u16) };
    try std.testing.expectEqual(@as(f64, std.math.maxInt(u16)), previewNote(long_note, long, 1).duration_beat);
}

test "a pen keeps its stamp length until the pointer leaves its cell" {
    var pen: MouseEdit = .{
        .kind = .resize,
        .from_draw = true,
        .source_pitch = 60,
        .source_step = 4,
        .target_pitch = 60,
        .target_step = 4,
        .duration_steps = 4,
    };
    updateMouseEdit(&pen, 60, 4);
    try std.testing.expectEqual(@as(u16, 4), pen.duration_steps);
    // Dragging right sizes it to the pointer, inclusive of its cell.
    updateMouseEdit(&pen, 60, 9);
    try std.testing.expectEqual(@as(u16, 6), pen.duration_steps);
    // And back left, down to a single step.
    updateMouseEdit(&pen, 60, 3);
    try std.testing.expectEqual(@as(u16, 1), pen.duration_steps);
}

fn penStride(cell_w: f32, ruler_stride: usize, subdivisions: usize) usize {
    return if (cell_w < 1) @max(1, ruler_stride / subdivisions) else 1;
}

test "GUI piano pen counts visible cells in editing steps under a fractional meter" {
    const subdivisions = rulerSubdivisions(1, 8);
    const stride = gridStride(2000 * subdivisions, subdivisions, 1000);
    try std.testing.expectEqual(8, penStride(0.5, stride, subdivisions));
    try std.testing.expectEqual(1, penStride(2, 4, subdivisions));
}

test "a pen stamps and resizes by the visible grid stride" {
    var pen: MouseEdit = .{
        .kind = .resize,
        .from_draw = true,
        .draw_stride = 4,
        .source_pitch = 60,
        .source_step = 8,
        .target_pitch = 60,
        .target_step = 8,
        .duration_steps = 4,
    };
    updateMouseEdit(&pen, 60, 11);
    try std.testing.expectEqual(@as(u16, 4), pen.duration_steps);
    updateMouseEdit(&pen, 60, 12);
    try std.testing.expectEqual(@as(u16, 8), pen.duration_steps);
}

const scale_labels: [:0]const u8 = blk: {
    var labels: [:0]const u8 = "";
    for (std.meta.tags(ws.theory.ScaleType)) |kind| labels = labels ++ kind.label() ++ "\x00";
    break :blk labels;
};

fn gridControlsWidth(frame_h: f32, division_w: f32) f32 {
    // Four square icon buttons and the gaps in widgets.noteGridControls.
    return 4 * (frame_h + 2 * gui_style.space_sm) + 3 * gui_style.space_xs + 12 + division_w;
}

test "GUI piano scale choices keep their enum order and reserve the grid controls" {
    var names = std.mem.tokenizeScalar(u8, scale_labels, 0);
    for (std.meta.tags(ws.theory.ScaleType), 0..) |kind, index| {
        try std.testing.expectEqual(index, @intFromEnum(kind));
        try std.testing.expectEqualStrings(kind.label(), names.next().?);
    }
    try std.testing.expectEqual(null, names.next());
    try std.testing.expectEqual(224, gridControlsWidth(25, 36));
}

fn drawToolbar(app: anytype) void {
    const right = zgui.getCursorScreenPos()[0] + zgui.getContentRegionAvail()[0];
    var scale_on = app.core.session.project.scale != null;
    if (widgets.toggle("SCALE", &scale_on)) {
        app.core.setScale(if (scale_on) .{} else null);
    }
    if (app.core.session.project.scale) |scale| {
        zgui.sameLine(.{ .spacing = 8 });
        var root: i32 = scale.root;
        const combo_padding = zgui.getFrameHeight() + 2 * zgui.getStyle().frame_padding[0];
        var root_w: f32 = 0;
        for (0..12) |pc| root_w = @max(root_w, zgui.calcTextSize(ws.theory.pitchClassName(@intCast(pc)), .{})[0]);
        zgui.setNextItemWidth(root_w + combo_padding);
        if (zgui.combo("##piano-scale-root", .{
            .current_item = &root,
            .items_separated_by_zeros = "C\x00C#\x00D\x00D#\x00E\x00F\x00F#\x00G\x00G#\x00A\x00A#\x00B\x00",
        })) {
            var next = scale;
            next.root = @intCast(root);
            app.core.setScale(next);
        }

        zgui.sameLine(.{ .spacing = 8 });
        var kind: i32 = @intFromEnum(scale.kind);
        var scale_w: f32 = 0;
        for (std.meta.tags(ws.theory.ScaleType)) |item| scale_w = @max(scale_w, zgui.calcTextSize(item.label(), .{})[0]);
        zgui.setNextItemWidth(scale_w + combo_padding);
        if (zgui.combo("##piano-scale-kind", .{ .current_item = &kind, .items_separated_by_zeros = scale_labels })) {
            var next = scale;
            next.kind = @enumFromInt(kind);
            app.core.setScale(next);
        }
    }

    zgui.sameLine(.{ .spacing = 12 });
    _ = widgets.toggle("GHOST NOTES", &app.core.piano_ghost);

    zgui.sameLine(.{ .spacing = 12 });
    _ = widgets.toggle("PITCH BEND", &app.piano_pitch_bend);

    zgui.sameLine(.{ .spacing = 12 });
    var triplet = app.core.piano_grid == .triplet;
    if (widgets.toggle("TRIPLET", &triplet)) {
        app.core.handleKey(.{ .char = 'T' }, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds);
    }

    const division = app.core.pianoGridLabel();
    const grid_w = gridControlsWidth(zgui.getFrameHeight(), zgui.calcTextSize(division, .{})[0]);
    if (zgui.getItemRectMax()[0] + gui_style.space_sm + grid_w <= right)
        zgui.sameLine(.{ .spacing = gui_style.space_sm });
    widgets.noteGridControls(&app.core, division, true);
}

const ruler_h: f32 = 24;
const controller_h: f32 = 96;

fn keyLabelLayout(row_h: f32, font_size: f32) struct { size: f32, inset: f32 } {
    const size = @min(row_h, font_size);
    return .{ .size = size, .inset = @round((row_h - size) * 0.5) };
}

test "GUI piano key names stay inside narrow rows and centre in tall ones" {
    const small = keyLabelLayout(8, 17);
    try std.testing.expectEqual(8, small.size);
    try std.testing.expectEqual(0, small.inset);
    try std.testing.expectEqual(1, keyLabelLayout(18, 17).inset);
    const large = keyLabelLayout(48, 17);
    try std.testing.expectEqual(17, large.size);
    try std.testing.expectEqual(16, large.inset);
}

fn visiblePitchRows(available_h: f32, row_h: f32, spacing: f32) usize {
    // The spacer between the canvas and controller takes a gap on each side.
    const height = available_h - ruler_h - controller_h - 2 * spacing;
    return @intFromFloat(std.math.clamp(@floor(height / row_h), 1, 88));
}

test "GUI piano reserves the controller lane below whole pitch rows" {
    for ([_]f32{ 417, 517, 717 }) |available| {
        for ([_]f32{ 8, 18, 48 }) |row_h| {
            const rows = visiblePitchRows(available, row_h, 8);
            const used = @as(f32, @floatFromInt(rows)) * row_h + ruler_h + controller_h + 16;
            try std.testing.expect(used <= available);
            try std.testing.expect(used + row_h > available or rows == 88);
        }
    }
    try std.testing.expectEqual(1, visiblePitchRows(0, 48, 8));
    try std.testing.expectEqual(88, visiblePitchRows(1600, 8, 8));
}

pub fn draw(app: anytype) void {
    if (app.core.piano_track >= app.core.session.racks.items.len) return;
    const rack = app.core.session.racks.items[app.core.piano_track];
    const pp = if (rack.pattern_player) |*p| p else {
        zgui.textDisabled("Choose a melodic instrument", .{});
        return;
    };
    drawToolbar(app);
    zgui.spacing();
    // Wide enough for the velocity lane's header below it, which is the
    // longest thing the gutter has to hold ("VELOCITY", not a key name).
    const gutter_w: f32 = 66;
    const row_h: f32 = gui_style.piano_row_height;
    const available = zgui.getContentRegionAvail();
    const row_count = visiblePitchRows(available[1], row_h, zgui.getStyle().item_spacing[1]);
    piano_ed.followPitch(&app.core, @intCast(row_count));
    const top_pitch = topPitch(app.core.piano_scroll_pitch, row_count);
    const bottom_pitch: u7 = top_pitch -| @as(u7, @intCast(row_count - 1));
    const canvas_w = @max(320, available[0]);
    const canvas_h = ruler_h + row_h * @as(f32, @floatFromInt(row_count));
    const origin = zgui.getCursorScreenPos();
    zgui.setNextItemAllowOverlap();
    _ = zgui.invisibleButton("piano-roll-canvas", .{ .w = canvas_w, .h = canvas_h });
    const hovered = zgui.isItemHovered(.{});
    const mouse = zgui.getMousePos();
    const draw_list = zgui.getWindowDrawList();
    const grid_x = origin[0] + gutter_w;
    const grid_y = origin[1] + ruler_h;
    const grid_w = canvas_w - gutter_w;
    const beats: f32 = @floatCast(@max(1.0, pp.length_beats));
    const beat_w = grid_w / beats;

    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + canvas_w, origin[1] + canvas_h }, .col = color(theme.bg0) });
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + gutter_w, origin[1] + ruler_h }, .col = color(theme.bg2) });

    const key_label = keyLabelLayout(row_h, zgui.getFontSize());
    // Keep the keyboard's light and dark keys in the same order when the
    // rest of the interface switches polarity.
    const accidental = if (theme.light) theme.fg1 else theme.bg1;
    const natural = if (theme.light) theme.bg1 else theme.fg1;
    const dark = if (theme.light) theme.fg0 else theme.bg0;
    const light = if (theme.light) theme.bg0 else theme.fg0;
    const over_keys = hovered and mouse[0] < grid_x and mouse[1] >= grid_y;
    zgui.pushFont(null, key_label.size);
    for (0..row_count) |row| {
        const pitch = rowPitch(top_pitch, row) orelse break;
        const y = grid_y + @as(f32, @floatFromInt(row)) * row_h;
        const black = isBlackKey(pitch);
        const tone = piano_ed.scaleTone(app.core.session.project.scale, pitch);
        const row_color = switch (tone) {
            .root => theme.bg3,
            .out_scale => theme.line_soft,
            .in_scale, .unscaled_white => theme.bg2,
            .unscaled_black => theme.bg1,
        };
        draw_list.addRectFilled(.{ .pmin = .{ grid_x, y }, .pmax = .{ origin[0] + canvas_w, y + row_h }, .col = color(row_color) });
        const key_color = if (black) accidental else natural;
        draw_list.addRectFilled(.{ .pmin = .{ origin[0], y }, .pmax = .{ grid_x, y + row_h }, .col = color(key_color) });
        if (black) draw_list.addRectFilled(.{ .pmin = .{ origin[0], y + 1 }, .pmax = .{ origin[0] + 37, y + row_h - 1 }, .col = color(dark) });
        if (over_keys and mouse[1] >= y and mouse[1] < y + row_h) {
            zgui.setMouseCursor(.hand);
            widgets.accentMark(draw_list, .{ origin[0], y + 1 }, .{ origin[0] + 4, y + row_h - 1 }, theme.audio);
        }
        draw_list.addLine(.{ .p1 = .{ origin[0], y + row_h }, .p2 = .{ origin[0] + canvas_w, y + row_h }, .col = color(theme.line), .thickness = if (@mod(pitch, 12) == 0) 1.5 else 1 });
        var note_buf: [5]u8 = undefined;
        const note_name = ws.midi.noteName(pitch, &note_buf);
        const label_x = grid_x - zgui.calcTextSize(note_name, .{})[0] - 4;
        draw_list.addText(.{ label_x, y + key_label.inset }, color(if (black) light else dark), "{s}", .{note_name});
    }
    zgui.popFont();

    const steps_per_beat: usize = app.core.pianoStepsPerBeat();
    // Capped at what a u16 step index holds: every `pointer_step` below is
    // taken modulo this and then narrowed to u16 (MouseEdit's fields, the
    // cursor), and a loop long enough to overflow that is reachable - see
    // `pattern.clampStep`.
    const steps: usize = @intFromFloat(std.math.clamp(
        @ceil(beats * @as(f32, @floatFromInt(steps_per_beat))),
        1,
        @as(f32, std.math.maxInt(u16)),
    ));
    // The final snap cell can extend past a fractional pattern end.
    draw_list.pushClipRect(.{ .pmin = .{ grid_x, origin[1] }, .pmax = .{ grid_x + grid_w, origin[1] + canvas_h }, .intersect_with_current = true });
    if (app.core.modal.mode == .visual) {
        const anchor = @min(@as(usize, app.core.piano_visual_anchor orelse app.core.piano_cursor_step), steps - 1);
        const cursor_step = @min(@as(usize, app.core.piano_cursor_step), steps - 1);
        const lo = @min(anchor, cursor_step);
        const hi = @max(anchor, cursor_step);
        const x1 = grid_x + @as(f32, @floatFromInt(lo)) * beat_w / @as(f32, @floatFromInt(steps_per_beat));
        const x2 = @min(grid_x + grid_w, grid_x + @as(f32, @floatFromInt(hi + 1)) * beat_w / @as(f32, @floatFromInt(steps_per_beat)));
        // The pitch axis: `v` (blockwise) bounds it to the anchored band,
        // `V` (linewise) leaves the anchor null and the rectangle spans every
        // row. Rows run high-pitch-first, so the band's high pitch is the top
        // edge; clamped to the visible window.
        const band = shared_step_grid.rowRange(u7, app.core.piano_visual_pitch_anchor, app.core.piano_cursor_pitch, 128);
        const y1 = grid_y + @as(f32, @floatFromInt(@as(usize, top_pitch) -| @min(band.hi, top_pitch))) * row_h;
        const y2 = grid_y + @as(f32, @floatFromInt(@min(row_count, @as(usize, top_pitch) -| band.lo + 1))) * row_h;
        if (y2 > y1) {
            // The edit sub-mode (visual + enter) recolours the rectangle: the
            // same keys now move notes instead of the selection, so the mode
            // has to be readable off the grid, not just the status line.
            const tint = if (app.core.piano_visual_edit) theme.modulation else theme.rhythm;
            draw_list.addRectFilled(.{ .pmin = .{ x1, y1 }, .pmax = .{ x2, y2 }, .col = color(.{ tint[0], tint[1], tint[2], 0.12 }) });
            draw_list.addRect(.{ .pmin = .{ x1 + 1, y1 + 1 }, .pmax = .{ x2 - 1, y2 - 1 }, .col = color(.{ tint[0], tint[1], tint[2], 0.55 }), .thickness = 1 });
        }
    }
    const subdivisions = rulerSubdivisions(steps_per_beat, app.core.session.project.meter_denominator);
    const ruler_spb = steps_per_beat * subdivisions;
    const ruler_stride = gridStride(steps * subdivisions, ruler_spb, grid_w);
    // Thin the text independently of the grid and the pen. When a full
    // beat label would touch its neighbour, label only the bars.
    const project = &app.core.session.project;
    const last_bar = rulerMark(project, steps * subdivisions - 1, ruler_spb).bar;
    var label_buf: [32]u8 = undefined;
    const longest = std.fmt.bufPrint(&label_buf, "{d}.{d}", .{ last_bar, project.beats_per_bar }) catch unreachable;
    const show_beats = beatLabelsFit(beat_w, project.meter_denominator, zgui.calcTextSize(longest, .{})[0]);
    var next_label = grid_x;
    for (0..steps * subdivisions / ruler_stride + 1) |line| {
        const step = line * ruler_stride;
        const mark = rulerMark(project, step, ruler_spb);
        if (!mark.on_beat and step % subdivisions != 0) continue;
        const x = grid_x + @as(f32, @floatFromInt(step)) * beat_w / @as(f32, @floatFromInt(ruler_spb));
        if (x > grid_x + grid_w) break;
        const on_beat = mark.on_beat;
        const on_bar = mark.on_bar;
        const tick = on_beat and (show_beats or on_bar) and x >= next_label;
        draw_list.addLine(.{ .p1 = .{ x, if (tick) origin[1] else grid_y }, .p2 = .{ x, origin[1] + canvas_h }, .col = color(if (on_bar) theme.bg5 else if (on_beat) theme.bg4 else theme.line), .thickness = if (on_bar) 2 else 1 });
        if (!tick or step >= steps * subdivisions) continue;
        const label = if (show_beats)
            std.fmt.bufPrint(&label_buf, "{d}.{d}", .{ mark.bar, mark.beat }) catch unreachable
        else
            std.fmt.bufPrint(&label_buf, "{d}", .{mark.bar}) catch unreachable;
        next_label = x + zgui.calcTextSize(label, .{})[0] + 10;
        if (next_label <= grid_x + grid_w) draw_list.addText(.{ x + 5, origin[1] + 4 }, color(theme.fg2), "{s}", .{label});
    }

    if (app.core.piano_ghost) {
        for (app.core.session.racks.items, 0..) |other_rack, track_index| {
            if (track_index == app.core.piano_track) continue;
            const ghost_pp = if (other_rack.pattern_player) |*p| p else continue;
            const accent = trackColor(app.core.session.project.tracks.items[track_index].color);
            while (!ghost_pp.notes_lock.tryLock()) std.atomic.spinLoopHint();
            for (ghost_pp.notes[0..ghost_pp.note_count]) |note| {
                if (note.pitch < bottom_pitch or note.pitch > top_pitch) continue;
                const x = grid_x + @as(f32, @floatCast(note.start_beat)) * beat_w;
                const right = noteRight(x, @as(f32, @floatCast(note.duration_beat)) * beat_w, grid_x + grid_w) orelse continue;
                const y = grid_y + @as(f32, @floatFromInt(top_pitch - note.pitch)) * row_h + 3;
                draw_list.addRectFilled(.{ .pmin = .{ x + 1, y }, .pmax = .{ right, y + row_h - 6 }, .col = color(.{ accent[0], accent[1], accent[2], 0.13 }), .rounding = 2 });
                draw_list.addRect(.{ .pmin = .{ x + 1, y }, .pmax = .{ right, y + row_h - 6 }, .col = color(.{ accent[0], accent[1], accent[2], 0.48 }), .rounding = 2, .thickness = 1 });
            }
            ghost_pp.notes_lock.unlock();
        }
    }

    // Match noteCovering's first hit during the existing draw pass.
    var find_hover = hovered and !app.piano_pitch_bend and app.piano_mouse_edit == null and mouse[0] >= grid_x;
    while (!pp.notes_lock.tryLock()) std.atomic.spinLoopHint();
    for (pp.notes[0..pp.note_count]) |source_note| {
        const note = previewNote(source_note, app.piano_mouse_edit, steps_per_beat);
        if (note.pitch < bottom_pitch or note.pitch > top_pitch) continue;
        const x = grid_x + @as(f32, @floatCast(note.start_beat)) * beat_w;
        const right = noteRight(x, @as(f32, @floatCast(note.duration_beat)) * beat_w, grid_x + grid_w) orelse continue;
        const y = grid_y + @as(f32, @floatFromInt(top_pitch - note.pitch)) * row_h + 2;
        const start_step: u16 = ws.dsp.pattern.clampStep(@floor(note.start_beat * @as(f64, @floatFromInt(steps_per_beat))));
        const selected = app.core.piano_cursor_pitch == note.pitch and app.core.piano_cursor_step == start_step;
        const note_alpha = 0.62 + std.math.clamp(note.velocity, 0, 1) * 0.38;
        draw_list.addRectFilled(.{ .pmin = .{ x + 1, y }, .pmax = .{ right, y + row_h - 4 }, .col = color(.{ theme.audio[0], theme.audio[1], theme.audio[2], note_alpha }), .rounding = 3 });
        drawPitchBendCurve(
            draw_list,
            note.pitch_bend,
            x + 2,
            right - 1,
            y + 1,
            y + row_h - 5,
            if (selected) theme.focus else .{ theme.fg0[0], theme.fg0[1], theme.fg0[2], 0.72 },
            if (selected) 2.0 else 1.3,
        );
        draw_list.addLine(.{ .p1 = .{ x + 3, y + 2 }, .p2 = .{ x + 3, y + row_h - 6 }, .col = color(.{ theme.fg0[0], theme.fg0[1], theme.fg0[2], 0.72 }), .thickness = 2 });
        if (selected) {
            widgets.focusRect(draw_list, .{ x, y - 1 }, .{ right + 1, y + row_h - 3 }, 3, theme.focus);
            widgets.accentMark(draw_list, .{ @max(x + 2, right - 5), y + 2 }, .{ right, y + row_h - 6 }, theme.focus);
        }
        if (find_hover and mouse[0] >= x and mouse[1] >= y - 2 and mouse[1] < y + row_h - 2) {
            const end_x = grid_x + @as(f32, @floatCast(note.start_beat + note.duration_beat)) * beat_w;
            if (mouse[0] >= end_x) continue;
            find_hover = false;
            const kind = noteEditKind(mouse[0], x, end_x);
            zgui.setMouseCursor(if (kind == .move) .resize_all else .resize_ew);
            if (kind != .move and right - x >= 5) {
                const edge_x = if (kind == .resize_left) x + 3 else right - 2;
                draw_list.addLine(.{ .p1 = .{ edge_x, y + 1 }, .p2 = .{ edge_x, y + row_h - 5 }, .col = color(theme.bg0), .thickness = 2 });
            }
        }
    }
    pp.notes_lock.unlock();

    if (app.core.piano_cursor_pitch >= bottom_pitch and app.core.piano_cursor_pitch <= top_pitch and app.core.piano_cursor_step < steps) {
        const onset = piano_ed.noteStartingInStep(&app.core, pp, app.core.piano_cursor_pitch, app.core.piano_cursor_step);
        const cursor_beat = if (onset) |note| note.start_beat else @as(f64, @floatFromInt(app.core.piano_cursor_step)) / @as(f64, @floatFromInt(steps_per_beat));
        const cursor_x = grid_x + @as(f32, @floatCast(cursor_beat)) * beat_w;
        const cursor_y = grid_y + @as(f32, @floatFromInt(top_pitch - app.core.piano_cursor_pitch)) * row_h;
        const cursor_beats = if (onset) |note| note.duration_beat else app.core.piano_note_len;
        const cursor_w = @max(2, @as(f32, @floatCast(cursor_beats)) * beat_w);
        const cursor_right = @min(cursor_x + cursor_w - 1, origin[0] + canvas_w - 1);
        draw_list.addRectFilled(.{
            .pmin = .{ cursor_x + 1, cursor_y + 1 },
            .pmax = .{ cursor_right, cursor_y + row_h - 1 },
            .col = color(.{ theme.focus[0], theme.focus[1], theme.focus[2], 0.18 }),
            .rounding = 2,
        });
        draw_list.addRect(.{
            .pmin = .{ cursor_x + 1, cursor_y + 1 },
            .pmax = .{ cursor_right, cursor_y + row_h - 1 },
            .col = color(theme.focus),
            .rounding = 2,
            .thickness = 2,
        });
    }

    const snap = app.core.session.engine.uiSnapshot();
    if (snap.playing) {
        const play_beat = @mod(app.core.session.project.beatAtFrames(snap.position_frames), pp.length_beats);
        const x = grid_x + @as(f32, @floatCast(play_beat)) * beat_w;
        plot.timeHead(draw_list, x, origin[1], origin[1] + canvas_h);
    }

    if (app.piano_pitch_bend) drawPitchBendOverlay(app, pp, grid_x, grid_y, beat_w, row_h, row_count, top_pitch, bottom_pitch);
    draw_list.popClipRect();

    const cell_w = beat_w / @as(f32, @floatFromInt(steps_per_beat));
    const pointer_step: usize = @intFromFloat(std.math.clamp(@floor((mouse[0] - grid_x) / cell_w), 0, @as(f32, @floatFromInt(steps - 1))));
    const pointer_row: usize = @intFromFloat(std.math.clamp(@floor((mouse[1] - grid_y) / row_h), 0, @as(f32, @floatFromInt(row_count - 1))));
    const pointer_pitch: u7 = rowPitch(top_pitch, pointer_row) orelse 0;

    // Key gutter: click (or slide down the keys) to hear the pitch, FL's
    // preview keyboard. Selects the row too, matching the drum/slicer
    // gutter-click convention.
    if (over_keys and zgui.isMouseDown(.left)) {
        if (zgui.isMouseClicked(.left) or pointer_pitch != app.core.piano_cursor_pitch) {
            app.core.piano_cursor_pitch = pointer_pitch;
            app.core.playNote(app.core.piano_track, pointer_pitch, app.core.now_ns);
        }
    }

    // Scroll wheel over the roll: pitch by semitone, Mod for an octave
    // (the GUI's Mod-is-coarse scroll convention), shift for FL's
    // horizontal scroll. Routed through the keys so audition and the shared
    // cursor-follow scrolling come along.
    if (hovered and gui_style.wheel_delta != 0) {
        gui_style.wheel_consumed = true;
        const up = gui_style.wheel_delta > 0;
        if (zgui.isKeyDown(.mod_alt)) {
            if (app.core.modal.mode == .normal and mouse[0] >= grid_x and mouse[1] >= grid_y) {
                const beat: f64 = (mouse[0] - grid_x) / beat_w;
                if (pp.noteCovering(pointer_pitch, beat)) |note|
                    piano_ed.nudgeOnset(&app.core, pp, note, if (up) -app.core.takeCount() else app.core.takeCount());
            }
        } else {
            const key: u8 = if (zgui.isKeyDown(.mod_shift))
                (if (up) 'h' else 'l')
            else if (gui_style.modDown())
                (if (up) 'K' else 'J')
            else
                (if (up) 'k' else 'j');
            app.core.handleKey(.{ .char = key }, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds);
        }
    }

    if (!app.piano_pitch_bend and hovered and mouse[0] >= grid_x and mouse[1] >= grid_y) {
        const pointer_beat = @as(f64, @floatCast((mouse[0] - grid_x) / beat_w));
        if (zgui.isMouseClicked(.left)) {
            if (pp.noteCovering(pointer_pitch, pointer_beat)) |note| {
                const source_step: u16 = ws.dsp.pattern.clampStep(@floor(note.start_beat * @as(f64, @floatFromInt(steps_per_beat))));
                const start_x = grid_x + @as(f32, @floatCast(note.start_beat)) * beat_w;
                const end_x = grid_x + @as(f32, @floatCast(note.start_beat + note.duration_beat)) * beat_w;
                app.core.piano_cursor_pitch = note.pitch;
                app.core.piano_cursor_step = source_step;
                app.piano_mouse_edit = .{
                    .kind = noteEditKind(mouse[0], start_x, end_x),
                    .source_pitch = note.pitch,
                    .source_step = source_step,
                    .source_beat = note.start_beat,
                    .grab_step_offset = @intCast(pointer_step -| source_step),
                    .target_pitch = note.pitch,
                    .target_step = source_step,
                    .duration_steps = @max(1, ws.dsp.pattern.clampStep(@round(note.duration_beat * @as(f64, @floatFromInt(steps_per_beat))))),
                    .clone = zgui.isKeyDown(.mod_shift),
                };
            } else {
                // Thinning ruler lines must not silently change the snap.
                // Fall back to visible cells only for subpixel divisions.
                const draw_stride = penStride(cell_w, ruler_stride, subdivisions);
                const draw_step = pointer_step / draw_stride * draw_stride;
                if (piano_ed.insertNoteAt(&app.core, pointer_pitch, @intCast(draw_step), @intCast(draw_stride))) {
                    // FL's draw gesture: the note is placed on press and the
                    // drag that follows sizes it, so `resize` picks up where the
                    // insert left off (see `from_draw`).
                    app.piano_mouse_edit = .{
                        .kind = .resize,
                        .from_draw = true,
                        .draw_stride = @intCast(draw_stride),
                        .source_pitch = pointer_pitch,
                        .source_step = @intCast(draw_step),
                        .target_pitch = pointer_pitch,
                        .target_step = @intCast(draw_step),
                        .duration_steps = @intCast(draw_stride),
                    };
                }
            }
        } else if (zgui.isMouseDown(.right)) {
            // Right-drag is an erase brush (FL's delete tool): every note
            // swept goes, and the whole sweep is one undo entry - the same
            // record-once-per-gesture split the velocity lane's drag uses.
            if (pp.noteCovering(pointer_pitch, pointer_beat)) |note| {
                if (!app.core.piano_erase_active) {
                    history.recordMelodic(&app.core, app.core.piano_track);
                    app.core.piano_erase_active = true;
                }
                _ = piano_ed.eraseNoteAt(&app.core, note.pitch, note.start_beat);
            }
        }
    }

    if (!app.piano_pitch_bend and zgui.isMouseDown(.left)) {
        if (app.piano_mouse_edit) |*edit| {
            zgui.setMouseCursor(if (edit.kind == .move) .resize_all else .resize_ew);
            const delta = zgui.getMouseDragDelta(.left, .{});
            if (delta[0] != 0 or delta[1] != 0) edit.dragged = true;
            const before = edit.target_pitch;
            updateMouseEdit(edit, pointer_pitch, pointer_step);
            // Dragging a note across rows previews each pitch it lands on,
            // like FL's audible drag.
            if (edit.kind == .move and edit.target_pitch != before) {
                app.core.playNote(app.core.piano_track, edit.target_pitch, app.core.now_ns);
            }
        }
    }

    if (!app.piano_pitch_bend and zgui.isMouseReleased(.left)) {
        if (app.piano_mouse_edit) |*active| {
            updateMouseEdit(active, pointer_pitch, pointer_step);
            const edit = active.*;
            if (edit.from_draw) {
                piano_ed.setDrawnLength(&app.core, edit.source_pitch, edit.source_step, edit.duration_steps);
            } else if (edit.dragged) {
                const beat = edit.source_beat.?;
                switch (edit.kind) {
                    .move => _ = piano_ed.moveNoteTo(&app.core, edit.source_pitch, beat, edit.target_pitch, edit.target_step, edit.clone),
                    .resize => _ = piano_ed.resizeNoteSteps(&app.core, edit.source_pitch, beat, edit.duration_steps),
                    .resize_left => _ = piano_ed.resizeNoteFromLeft(&app.core, edit.source_pitch, beat, edit.target_step),
                }
            }
            app.piano_mouse_edit = null;
        }
    }
    zgui.spacing();
    drawVelocityLane(app, pp, canvas_w, gutter_w, beats, controller_h);
}

fn drawPitchBendOverlay(app: anytype, pp: *ws.dsp.PatternPlayer, grid_x: f32, grid_y: f32, beat_w: f32, row_h: f32, row_count: usize, top_pitch: u7, bottom_pitch: u7) void {
    const steps_per_beat = app.core.pianoStepsPerBeat();
    const selected_ptr = piano_ed.noteStartingInStep(&app.core, pp, app.core.piano_cursor_pitch, app.core.piano_cursor_step) orelse return;
    const selected = selected_ptr.*;
    if (selected.duration_beat <= 0.0) return;

    var points: [ws.dsp.pattern.max_pitch_bend_points]widgets.CurvePoint = undefined;
    for (selected.pitch_bend.points[0..selected.pitch_bend.count], points[0..selected.pitch_bend.count]) |point, *dst| {
        dst.* = .{ .beat = @as(f64, point.position) * selected.duration_beat, .value = point.semitones };
    }
    const selected_x = grid_x + @as(f32, @floatCast(selected.start_beat)) * beat_w;
    const selected_w = @max(8.0, @as(f32, @floatCast(selected.duration_beat)) * beat_w);
    const saved_cursor = zgui.getCursorScreenPos();
    zgui.setCursorScreenPos(.{ selected_x, grid_y });
    const result = widgets.curveEditor("##piano-pitch-bend-curve", .{
        .points = points[0..selected.pitch_bend.count],
        .beat_hi = selected.duration_beat,
        .value_lo = @as(f32, @floatFromInt(bottom_pitch)) - @as(f32, @floatFromInt(selected.pitch)) - 0.5,
        .value_hi = @as(f32, @floatFromInt(top_pitch)) - @as(f32, @floatFromInt(selected.pitch)) + 0.5,
        .snap_beats = 1.0 / @as(f64, @floatFromInt(steps_per_beat)),
        .grid_divisions = 0,
        .accent = theme.modulation,
        .width = selected_w,
        .height = row_h * @as(f32, @floatFromInt(row_count)),
        .transparent = true,
        .default_value = 0,
        .unbounded_values = true,
    });
    if (result.inserted) |point| {
        recordVelocityGesture(app);
        _ = piano_ed.setPitchBendPoint(&app.core, selected.pitch, app.core.piano_cursor_step, point.beat, point.value);
    }
    if (result.moved) |point| {
        recordVelocityGesture(app);
        _ = piano_ed.movePitchBendPoint(&app.core, selected.pitch, app.core.piano_cursor_step, point.index, point.beat, point.value);
    }
    if (result.removed) |beat| {
        recordVelocityGesture(app);
        _ = piano_ed.removePitchBendPoint(&app.core, selected.pitch, app.core.piano_cursor_step, beat);
    }
    zgui.setCursorScreenPos(saved_cursor);
}

fn controllerBarHeight(norm: f32, height: f32) f32 {
    // The base is inset two pixels. Leave three more for the fill so
    // the selection outline cannot swallow a minimum-value bar.
    return @max(5, norm * (height - 16));
}

test "GUI controller lane shows the minimum and preserves the centre and full scale" {
    const velocity = ws.dsp.pattern.NoteField.velocity;
    try std.testing.expectEqual(5, controllerBarHeight(velocity.norm(0.05), controller_h));
    try std.testing.expectEqual(40, controllerBarHeight(ws.dsp.pattern.NoteField.pan.norm(0), controller_h));
    try std.testing.expectEqual(80, controllerBarHeight(velocity.norm(1), controller_h));
}

fn drawVelocityLane(app: anytype, pp: *ws.dsp.PatternPlayer, width: f32, gutter_w: f32, beats: f32, height: f32) void {
    const origin = zgui.getCursorScreenPos();
    _ = zgui.invisibleButton("piano-velocity-lane", .{ .w = width, .h = height });
    const dragging = zgui.isItemActive();
    const draw_list = zgui.getWindowDrawList();
    const grid_x = origin[0] + gutter_w;
    const grid_w = width - gutter_w;
    const beat_w = grid_w / beats;
    // Before the notes_lock block below: the edit path locks for itself.
    if (dragging) dragVelocity(app, pp, origin, grid_x, beat_w, height, zgui.getMousePos());
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + width, origin[1] + height }, .col = color(theme.bg0) });
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ grid_x, origin[1] + height }, .col = color(theme.bg2) });
    const field = app.core.piano_note_field;
    var head_buf: [24]u8 = undefined;
    const head = std.ascii.upperString(&head_buf, field.label());
    // Clipped to the gutter, because neither string is guaranteed to fit one:
    // the gutter is as wide as the piano roll's key labels need, the font is
    // whatever `gui_font_size` says, and a name like MICROTUNE at 20pt runs
    // well past both. Overflow used to spill under the first velocity bar.
    draw_list.pushClipRect(.{ .pmin = origin, .pmax = .{ grid_x, origin[1] + height }, .intersect_with_current = true });
    // Styled as a section title, the same as every other panel header.
    gui_style.pushFont(.caption);
    draw_list.addText(.{ origin[0] + 4, origin[1] + 8 }, color(theme.fg2), "{s}", .{head});
    gui_style.popFont();
    draw_list.popClipRect();

    draw_list.pushClipRect(.{ .pmin = .{ grid_x, origin[1] }, .pmax = .{ grid_x + grid_w, origin[1] + height }, .intersect_with_current = true });
    defer draw_list.popClipRect();
    const steps_per_beat = app.core.pianoStepsPerBeat();
    const beat_count: usize = @intFromFloat(@ceil(beats));
    const beat_stride = gridStride(beat_count, 1, grid_w);
    for (0..beat_count / beat_stride + 1) |line| {
        const beat = line * beat_stride;
        const x = grid_x + @as(f32, @floatFromInt(beat)) * beat_w;
        draw_list.addLine(.{ .p1 = .{ x, origin[1] }, .p2 = .{ x, origin[1] + height }, .col = color(theme.line_soft), .thickness = 1 });
    }
    while (!pp.notes_lock.tryLock()) std.atomic.spinLoopHint();
    defer pp.notes_lock.unlock();
    for (pp.notes[0..pp.note_count]) |note| {
        const x = grid_x + @as(f32, @floatCast(note.start_beat)) * beat_w;
        const right = noteRight(x, beat_w / @as(f32, @floatFromInt(steps_per_beat)), grid_x + grid_w) orelse continue;
        // Normalised through the field's own range, so a bipolar pan reads
        // as a half-height bar at centre instead of an empty one.
        const bar_height = controllerBarHeight(field.norm(field.get(note)), height);
        const start_step: u16 = ws.dsp.pattern.clampStep(@floor(note.start_beat * @as(f64, @floatFromInt(steps_per_beat))));
        const selected = note.pitch == app.core.piano_cursor_pitch and start_step == app.core.piano_cursor_step;
        plot.valueBar(draw_list, x + 1, right, origin[1] + height - bar_height, origin[1] + height - 2, if (selected) theme.rhythm else theme.audio);
        if (selected) {
            draw_list.addRect(.{
                .pmin = .{ x, origin[1] + height - bar_height - 1 },
                .pmax = .{ right + 1, origin[1] + height - 1 },
                .col = color(theme.fg0),
                .rounding = 2,
                .thickness = 2,
            });
            draw_list.addLine(.{
                .p1 = .{ (x + right) * 0.5, origin[1] },
                .p2 = .{ (x + right) * 0.5, origin[1] + height },
                .col = color(.{ theme.rhythm[0], theme.rhythm[1], theme.rhythm[2], 0.42 }),
                .thickness = 1,
            });
        }
    }
}

fn beatLabelsFit(quarter_w: f32, denominator: u8, label_w: f32) bool {
    const beat_w = quarter_w * 4 / @as(f32, @floatFromInt(@max(1, denominator)));
    return beat_w >= label_w + 10;
}

test "GUI piano ruler uses the space between metrical beats for its labels" {
    try std.testing.expect(beatLabelsFit(862.0 / 16.0, 4, 24));
    try std.testing.expect(!beatLabelsFit(862.0 / 96.0, 4, 32));
    try std.testing.expect(!beatLabelsFit(1342.0 / 96.0, 4, 32));
    try std.testing.expect(!beatLabelsFit(60, 8, 24));
    try std.testing.expect(beatLabelsFit(68, 8, 24));
}

// Even a coarse editing grid needs a ruler mark halfway through a quarter in 7/8.
fn rulerSubdivisions(steps_per_beat: usize, denominator: u8) usize {
    const unit: usize = @max(denominator, 1);
    return unit / std.math.gcd(unit, steps_per_beat * 4);
}

fn rulerMark(project: *const ws.Project, step: usize, steps_per_beat: usize) struct { bar: usize, beat: usize, on_beat: bool, on_bar: bool } {
    // Pattern steps are subdivisions of a quarter, even on a triplet grid.
    const position = step * @max(project.meter_denominator, 1);
    const beat_units = steps_per_beat * 4;
    const bar_units = beat_units * @max(project.beats_per_bar, 1);
    return .{
        .bar = position / bar_units + 1,
        .beat = position % bar_units / beat_units + 1,
        .on_beat = position % beat_units == 0,
        .on_bar = position % bar_units == 0,
    };
}

test "GUI piano ruler follows the signature on straight and triplet grids" {
    var project = ws.Project.init(std.testing.allocator);
    defer project.deinit();
    project.beats_per_bar = 6;
    project.meter_denominator = 8;
    for ([_]usize{ 4, 6 }) |spb| {
        try std.testing.expectEqual(3, rulerMark(&project, spb, spb).beat);
        const second = rulerMark(&project, 3 * spb, spb);
        try std.testing.expect(second.on_bar);
        try std.testing.expectEqual(2, second.bar);
        try std.testing.expectEqual(1, second.beat);
    }
    project.beats_per_bar = 7;
    const coarse = rulerSubdivisions(1, project.meter_denominator);
    try std.testing.expect(rulerMark(&project, 7, coarse).on_bar);
    try std.testing.expect(rulerMark(&project, 14, 4).on_bar);
    try std.testing.expect(!rulerMark(&project, 13, 4).on_beat);
    project.beats_per_bar = 3;
    project.meter_denominator = 2;
    try std.testing.expect(!rulerMark(&project, 12, 4).on_bar);
    try std.testing.expect(rulerMark(&project, 24, 4).on_bar);
}

fn gridStride(units: usize, units_per_beat: usize, width: f32) usize {
    const max_lines: usize = @intFromFloat(@max(1, @floor(@max(width, 1) / 4)));
    const raw = std.math.divCeil(usize, units, max_lines) catch unreachable;
    return if (raw <= 1) 1 else (std.math.divCeil(usize, raw, units_per_beat) catch unreachable) * units_per_beat;
}

test "piano grids bound work for long patterns" {
    try std.testing.expectEqual(@as(usize, 1), gridStride(64, 4, 800));
    try std.testing.expectEqual(@as(usize, 264), gridStride(65_535, 4, 1000));
    try std.testing.expectEqual(@as(usize, 263), gridStride(65_535, 1, 1000));
}

/// Drag a velocity bar to its new height, one note per frame under the
/// pointer, so sweeping sideways shapes a whole phrase. The bar's top edge
/// tracks the mouse exactly (see `bar_height` above), and the drag is one
/// undo entry: the gesture flag clears in `App.draw` when the button comes
/// up, the same split the automation lane's drag drawing uses.
fn dragVelocity(app: anytype, pp: *ws.dsp.PatternPlayer, origin: [2]f32, grid_x: f32, beat_w: f32, height: f32, mouse: [2]f32) void {
    if (mouse[0] < grid_x) return;
    const steps_per_beat = app.core.pianoStepsPerBeat();
    const cell_w = beat_w / @as(f32, @floatFromInt(steps_per_beat));
    const x = mouse[0] - grid_x;
    if (x >= @as(f32, @floatCast(pp.length_beats)) * beat_w) return;
    const note = velocityBarAt(pp, app.core.piano_cursor_pitch, x, beat_w, cell_w) orelse return;
    const field = app.core.piano_note_field;
    const wanted = field.fromNorm((origin[1] + height - mouse[1]) / (height - 16));
    if (@abs(wanted - field.get(note)) < 1e-4) return;
    recordVelocityGesture(app);
    _ = piano_ed.setNoteFieldAtBeat(&app.core, field, note.pitch, note.start_beat, wanted);
}

test "GUI velocity drags follow the exact off-grid note and keep a single undo" {
    var app: @import("../app.zig").App = .{ .core = try @import("../../ui/app.zig").App.init(std.testing.allocator, std.Io.failing) };
    defer app.deinit();
    try app.core.session.setInstrument(0, .poly_synth);
    app.core.view = .piano_roll;
    app.core.piano_cursor_pitch = 60;
    const pp = &app.core.session.racks.items[0].pattern_player.?;
    for ([_]u7{ 64, 60 }) |pitch| {
        pp.addNote(.{ .pitch = pitch, .start_beat = 0.4375, .duration_beat = 0.25, .velocity = 0.5 });
    }

    // One bar spans both sides of the grid line at x = 50.
    dragVelocity(&app, pp, .{ 0, 0 }, 0, 100, 96, .{ 45, 16 });
    try std.testing.expectEqual(1, pp.noteAt(60, 0.4375).?.velocity);
    dragVelocity(&app, pp, .{ 0, 0 }, 0, 100, 96, .{ 61, 96 });
    try std.testing.expectEqual(0.05, pp.noteAt(60, 0.4375).?.velocity);
    try std.testing.expectEqual(0.5, pp.noteAt(64, 0.4375).?.velocity);
    try std.testing.expectEqual(1, app.core.piano_cursor_step);
    try std.testing.expectEqual(1, app.core.history.undo_stack.items.len);
    history.doUndo(&app.core);
    try std.testing.expectEqual(0.5, pp.noteAt(60, 0.4375).?.velocity);
}

pub fn recordVelocityGesture(app: anytype) void {
    if (app.piano_velocity_edit_active) return;
    history.recordMelodic(&app.core, app.core.piano_track);
    app.piano_velocity_edit_active = true;
}

/// A chord stacks bars at one x position. Prefer the closest pitch, then the latest onset.
fn velocityBarAt(pp: *ws.dsp.PatternPlayer, cursor_pitch: u7, x: f32, beat_w: f32, cell_w: f32) ?ws.dsp.pattern.Note {
    while (!pp.notes_lock.tryLock()) std.atomic.spinLoopHint();
    defer pp.notes_lock.unlock();
    var best: ?ws.dsp.pattern.Note = null;
    var best_dist: u8 = std.math.maxInt(u8);
    for (pp.notes[0..pp.note_count]) |note| {
        const start = @as(f32, @floatCast(note.start_beat)) * beat_w;
        if (x < start or x >= start + @max(3, cell_w)) continue;
        const dist = @max(note.pitch, cursor_pitch) - @min(note.pitch, cursor_pitch);
        if (dist < best_dist or (dist == best_dist and note.start_beat > best.?.start_beat)) {
            best = note;
            best_dist = dist;
        }
    }
    return best;
}

const isBlackKey = ws.theory.isBlackKey;
