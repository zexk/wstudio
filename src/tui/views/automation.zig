//! Per-clip automation view and parameter picker. The input half lives
//! in editors/automation.zig.

const std = @import("std");
const ws = @import("wstudio");
const engine_mod = ws.engine;
const automation_mod = ws.dsp.automation;
const automation_ed = @import("../../ui/editors/automation.zig");
const AutomationFocus = automation_ed.AutomationFocus;
const style = @import("../style.zig");
const icons = @import("../../ui/icons.zig");

const rst = style.rst;
const bold = style.bold;
const dim = style.dim;
const acc = style.acc;
const sel = style.sel;
const blu = style.blu;
const yel = style.yel;
const red = style.red;
const endLine = style.endLine;

// Lower-eighths block glyphs, shortest to tallest - same idea as
// views/spectrum.zig's `eq_glyphs`, generalised to an arbitrary [lo, hi].
const level_glyphs = [_][]const u8{
    "\u{2581}", "\u{2582}", "\u{2583}", "\u{2584}",
    "\u{2585}", "\u{2586}", "\u{2587}", "\u{2588}",
};

/// Sub-cell levels a value fills, out of `graph_rows * 8` eighth-blocks -
/// the bar graph's whole vertical resolution. A null value (nothing on the
/// lane automates this target) draws no bar at all.
fn valueLevel(val: ?f32, range: [2]f32, graph_rows: usize) usize {
    const v = val orelse return 0;
    const norm = std.math.clamp((v - range[0]) / (range[1] - range[0]), 0.0, 1.0);
    const total: f32 = @floatFromInt(graph_rows * 8);
    const lvl: usize = @intFromFloat(@round(norm * total));
    return @max(lvl, 1); // floor values keep a visible ▁ baseline
}

// Left indent lives with the editor (ui/editors/automation.zig) so its mouse
// handler and this draw path agree on the step columns.
const gutter = automation_ed.gutter;

fn curveRange(app: anytype, target: AutomationFocus) [2]f32 {
    return switch (target) {
        .gain => .{ -40.0, 12.0 }, // wider than the persisted -60 floor - a
        // fade all the way to -60dB would otherwise pin the whole graph flat
        .pan => .{ -1.0, 1.0 },
        .synth_param => |t| automation_ed.targetRange(app, t),
    };
}

pub fn drawAutomation(
    app: anytype,
    w: *std.Io.Writer,
    rows: usize,
    cols: usize,
    snap: engine_mod.UiSnapshot,
) !void {
    const clip = automation_ed.currentClip(app) orelse {
        // Worded like the GUI's empty state - it is the same situation, not
        // an error: no clip under the cursor to hang a curve on.
        try w.writeAll(" ");
        try w.writeAll(icons.iconOr(icons.automation ++ " ", ""));
        try w.writeAll(bold ++ "AUTOMATION" ++ rst ++ dim ++ "  no clip selected - stamp a clip, then press a" ++ rst);
        try endLine(w);
        for (1..@max(1, rows -| 4)) |_| try endLine(w);
        return;
    };

    const track_name = if (app.automation_track < app.session.project.tracks.items.len)
        app.session.project.tracks.items[app.automation_track].name
    else
        "?";
    const target = app.automation_focus;
    var target_buf: [320]u8 = undefined;
    const target_label = automation_ed.focusLabel(app, target, &target_buf);

    const start_bar, const end_bar = automation_ed.clipBars(&app.session.project, clip);
    var bar_buf: [32]u8 = undefined;
    const bars = if (start_bar == end_bar)
        std.fmt.bufPrint(&bar_buf, "{d}", .{start_bar}) catch unreachable
    else
        std.fmt.bufPrint(&bar_buf, "{d}\u{2192}{d}", .{ start_bar, end_bar }) catch unreachable;
    const icon = icons.iconOr(icons.automation ++ " ", "");
    const title = bold ++ "AUTOMATION" ++ rst ++ "  \"";
    const span = "\"" ++ dim ++ "  bars " ++ rst;
    const hint = "  (tab curve, p parameter)";
    // Keep the bar span and the effect slot visible even on narrow terminals.
    const fixed = 1 + style.visibleWidth(icon) + style.visibleWidth(title ++ span) + style.visibleWidth(bars) + 3 + style.visibleWidth(target_label);
    try w.print(" {s}" ++ title, .{icon});
    try style.writeClamped(w, track_name, @max(8, cols -| fixed));
    try w.print(span ++ "{s}   " ++ acc ++ bold ++ "{s}" ++ rst, .{ bars, target_label });
    if (fixed + style.visibleWidth(track_name) + hint.len <= cols) try w.writeAll(dim ++ hint ++ rst);
    try endLine(w);

    // Bar lines in quarter-step units, scaled by the signature's beat unit
    // so a 6/8 bar is three quarter notes wide, not six - the same exact
    // integer trick the drum/slicer grids already use for their own rulers.
    const bar_units: u32 = @as(u32, @max(app.session.project.beats_per_bar, 1)) * 16;
    const meter_denominator: u32 = @max(app.session.project.meter_denominator, 1);
    const total_steps = @max(1, std.math.divCeil(u32, clip.length_ticks, 8) catch unreachable);
    var values: [1024]?f32 = undefined;
    const visible: u32 = @intCast(std.math.clamp(cols -| gutter, 1, values.len));

    if (app.automation_cursor_step < app.automation_scroll) app.automation_scroll = app.automation_cursor_step;
    if (app.automation_cursor_step >= app.automation_scroll + visible)
        app.automation_scroll = app.automation_cursor_step - visible + 1;
    const scroll = app.automation_scroll;

    const points = automation_ed.curvePointsConst(clip, target);
    const range = curveRange(app, target);
    const playhead = automation_ed.playheadBeat(clip, app.session.project.beatAtFrames(snap.position_frames), snap.playing);
    const play_step: ?u32 = if (playhead) |beat| @intFromFloat(@floor(beat * 4.0)) else null;

    // Visual-mode selection: a step range on the current curve only.
    const visual_active = app.modal.mode == .visual;
    const sel_anchor = app.automation_visual_anchor orelse app.automation_cursor_step;
    const sel_lo: u32 = @min(sel_anchor, app.automation_cursor_step);
    const sel_hi: u32 = @max(sel_anchor, app.automation_cursor_step);

    // Ruler: bar boundaries.
    try w.writeAll(dim ++ "   " ++ rst);
    var col: u32 = 0;
    while (col < visible and scroll + col <= total_steps) : (col += 1) {
        const step = scroll + col;
        try w.writeAll(if (@as(u64, step) * meter_denominator % bar_units == 0) blu ++ "|" ++ rst else " ");
    }
    try endLine(w);

    // Bar graph: each step is a column rising to its value, drawn over
    // several rows of eighth-blocks for real vertical resolution (one row
    // gave gain's 52dB span only 8 levels). Explicit points are bold+accent,
    // interpolated-only steps are dim, the cursor is reverse-video, a
    // visual-mode selection tints its range yellow (matching the piano
    // roll's `in_sel` convention).
    const graph_rows: usize = @max(1, @min(18, rows -| 7));
    for (values[0..visible], 0..) |*value, i|
        value.* = automation_ed.curveValue(app, clip, target, @as(f64, @floatFromInt(scroll + i)) * 0.25);
    // A dotted rule marks the fader or knob setting: the level the track
    // has wherever nothing automates it.
    const rest_row: ?usize = if (automation_ed.restValue(app, target)) |rest|
        (valueLevel(rest, range, graph_rows) - 1) / 8
    else
        null;
    for (0..graph_rows) |line| {
        const row_base = (graph_rows - 1 - line) * 8; // eighth-blocks below this row
        const on_rest = rest_row != null and rest_row.? == graph_rows - 1 - line;
        try w.writeAll(if (on_rest) dim ++ "\u{2504}\u{2504}\u{2504}" ++ rst else "   ");
        col = 0;
        while (col < visible and scroll + col <= total_steps) : (col += 1) {
            const step = scroll + col;
            const beat = @as(f64, @floatFromInt(step)) * 0.25;
            const is_cursor = step == app.automation_cursor_step;
            const is_point = automation_mod.hasPointAt(points, beat);
            const in_sel = visual_active and step >= sel_lo and step <= sel_hi;
            const rem = @min(valueLevel(values[col], range, graph_rows) -| row_base, 8);
            if (rem == 0) {
                // hairline above the cursor's bar so the column reads at
                // any height; other empty cells stay blank
                if (is_cursor) try w.writeAll(dim ++ "\u{2502}" ++ rst) else if (on_rest) try w.writeAll(dim ++ "\u{2504}" ++ rst) else try w.writeByte(' ');
                continue;
            }
            if (is_cursor) {
                try w.writeAll(sel);
            } else if (is_point) {
                try w.writeAll(bold);
                try w.writeAll(if (in_sel) yel else acc);
            } else if (in_sel) {
                try w.writeAll(yel);
            } else {
                try w.writeAll(dim);
            }
            try w.writeAll(level_glyphs[rem - 1]);
            if (is_cursor or is_point or in_sel) try w.writeAll(rst);
        }
        try endLine(w);
    }

    // Caret row marking the cursor column.
    try w.writeAll("   ");
    col = 0;
    while (col < visible and scroll + col <= total_steps) : (col += 1) {
        const step = scroll + col;
        if (step == app.automation_cursor_step) {
            try w.writeAll(if (play_step != null and step == play_step.?) red ++ "\u{25B2}" ++ rst else acc ++ "\u{25B2}" ++ rst);
        } else if (play_step != null and step == play_step.?) {
            try w.writeAll(red ++ "│" ++ rst);
        } else {
            try w.writeByte(' ');
        }
    }
    try endLine(w);

    const used = 3 + graph_rows;
    for (used..@max(used, rows -| 4)) |_| try endLine(w);
}

/// A bullet marks a parameter with a lane on this clip. Mouse hit testing
/// expects a title and a blank line before the shared rows.
pub fn drawAutomationParamPicker(app: anytype, w: *std.Io.Writer, rows: usize) !void {
    const clip = automation_ed.currentClip(app);
    const params = app.automation_picker.params;
    const filter = automation_ed.activeParamFilter(app);
    const rows_list = automation_ed.paramDisplayRows(app);
    const match_count = blk: {
        var n: usize = 0;
        for (rows_list) |r| if (r == .param) {
            n += 1;
        };
        break :blk n;
    };

    const title = bold ++ " AUTOMATE PARAM" ++ rst ++ acc ++ "  \"";
    var count_buf: [48]u8 = undefined;
    const count = std.fmt.bufPrint(&count_buf, "  {d} match{s}", .{ match_count, if (match_count == 1) "" else "es" }) catch unreachable;
    const suffix = 1 + count.len + if (filter.len > 0) 3 + style.visibleWidth(filter) else 0;
    try w.writeAll(title);
    try style.writeClamped(w, app.pickerTargetName(), @max(8, app.last_cols -| (style.visibleWidth(title) + suffix)));
    try w.print(acc ++ "\"" ++ rst ++ dim ++ "{s}", .{count});
    if (filter.len > 0) {
        try w.writeAll(rst ++ yel);
        try w.print("  /{s}", .{filter});
    }
    try w.writeAll(rst);
    try endLine(w);
    try endLine(w);

    // Scroll clamp keyed on the cursor's display row (headers count too) -
    // same "clamped at draw" convention drawTracks' vis_rows uses.
    var cursor_row: usize = 0;
    for (rows_list, 0..) |r, ri| {
        switch (r) {
            // zig fmt: off
            .param => |i| if (i == app.automation_param_cursor) { cursor_row = ri; break; },
            // zig fmt: on
            .header => {},
        }
    }
    // 2 rows of preamble (title + blank) already printed above, plus the
    // same 3-row bottom margin every other view's pad loop reserves - same
    // "vis_rows = rows - preamble - 3" shape drawTracks' vis_rows uses.
    const vis_rows: usize = rows -| 6;
    if (cursor_row < app.automation_param_scroll) app.automation_param_scroll = cursor_row;
    if (vis_rows > 0 and cursor_row >= app.automation_param_scroll + vis_rows)
        app.automation_param_scroll = cursor_row - vis_rows + 1;
    const scroll = app.automation_param_scroll;
    const last_visible = @min(rows_list.len, scroll + vis_rows);

    for (rows_list[scroll..last_visible]) |r| {
        switch (r) {
            .header => |name| {
                try w.writeAll(dim ++ bold);
                try w.print(" {s}", .{name});
                try w.writeAll(rst);
                try endLine(w);
            },
            .param => |i| {
                const p = params[i];
                const is_sel = i == app.automation_param_cursor;
                const has_lane = if (clip) |c| c.automation.findSynthParam(p.target.instance_id, p.target.param_id) != null else false;
                if (is_sel) try w.writeAll(sel);
                try w.writeAll(if (is_sel) "  > " else "    ");
                try w.writeAll(if (has_lane) "\u{2022} " else "  ");
                const width: usize = if (p.target.instance_id == 0) 12 else 28;
                try style.writeHighlighted(w, p.label, filter, if (is_sel) bold else sel, if (is_sel) sel else "", width);
                if (!is_sel) try w.writeAll(dim);
                try w.print(" {d:.2} .. {d:.2}", .{ p.range[0], p.range[1] });
                try w.writeAll(rst);
                try endLine(w);
            },
        }
    }
    if (match_count == 0) {
        try w.writeAll(dim);
        if (filter.len > 0)
            try w.print("    no match for /{s}", .{filter})
        else
            try w.writeAll("    NO PARAMETERS");
        try w.writeAll(rst);
        try endLine(w);
    }

    const used = 2 + (last_visible - scroll) + @intFromBool(match_count == 0);
    for (used..@max(used, rows -| 4)) |_| try endLine(w);
}
