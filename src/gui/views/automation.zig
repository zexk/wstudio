const std = @import("std");
const ws = @import("wstudio");
const zgui = @import("zgui");
const icons = @import("../../ui/icons.zig");
const automation_ed = @import("../../ui/editors/automation.zig");
const history = @import("../../ui/history.zig");
const style = @import("../style.zig");
const widgets = @import("../widgets.zig");
const plot = @import("../plot.zig");
const scroll = @import("../scroll.zig");
const picker = @import("picker.zig");
const tracks = @import("tracks.zig");

const color = style.color;
const trackColor = style.trackColor;
const theme = &style.palette;

/// The envelope pane yields to the point readout under it instead of pushing
/// it off screen (see scroll.PaneFit). One layout for every curve, so the fit
/// needs no key.
var pane_fit: scroll.PaneFit = .{};

pub fn draw(app: anytype) void {
    const clip = automation_ed.currentClip(&app.core);
    if (clip == null) {
        drawEmptyState();
        return;
    }

    const live_clip = clip.?;
    const length_beats: f32 = @floatCast(ws.time_grid.tickToBeat(live_clip.length_ticks));
    const value_range = automation_ed.curveRange(&app.core, app.core.automation_focus);
    const snap = app.core.session.engine.uiSnapshot();
    const playhead = automation_ed.playheadBeat(live_clip, app.core.session.project.beatAtFrames(snap.position_frames), snap.playing);

    drawTargetStrip(app, live_clip);
    zgui.spacing();
    drawCurveTitle(&app.core, live_clip);
    drawCurve(app, live_clip, @max(0.25, length_beats), value_range, playhead);
    const below_top = zgui.getCursorPosY();
    drawEditor(automation_ed.curvePointsConst(live_clip, app.core.automation_focus));
    pane_fit.settle(below_top, 0);
}

/// "Piston Sub / 61–64 / PAN": which track, bars and parameter a stroke on
/// the graph is about to change.
fn drawCurveTitle(core: anytype, clip: *const ws.Clip) void {
    const project = &core.session.project;
    const first, const last = automation_ed.clipBars(project, clip);
    const name = if (core.automation_track < project.tracks.items.len) project.tracks.items[core.automation_track].name else "?";
    var target_buf: [320]u8 = undefined;
    const target = automation_ed.focusLabel(core, core.automation_focus, &target_buf);
    var buf: [32]u8 = undefined;
    const bars = if (last == first)
        std.fmt.bufPrint(&buf, " / {d} / ", .{first}) catch unreachable
    else
        std.fmt.bufPrint(&buf, " / {d}\u{2013}{d} / ", .{ first, last }) catch unreachable;
    // The title widget has a 64-byte caption buffer. Keep the range and
    // target independent of how much of a long track name fits.
    titlePart(name, titleNameWidth(zgui.getContentRegionAvail()[0], zgui.calcTextSize(bars, .{})[0], zgui.calcTextSize(target, .{})[0]));
    zgui.sameLine(.{ .spacing = 0 });
    widgets.sectionTitle(bars, theme.modulation);
    zgui.sameLine(.{ .spacing = 0 });
    titlePart(target, zgui.getContentRegionAvail()[0]);
}

fn titleNameWidth(available: f32, bars: f32, target: f32) f32 {
    const room = @max(0, available - bars);
    return room - @min(room / 2, target);
}

test "automation title preserves the span and leaves room for long parameter names" {
    try std.testing.expectEqual(808, titleNameWidth(928, 80, 40));
    try std.testing.expectEqual(424, titleNameWidth(928, 80, 900));
    try std.testing.expectEqual(0, titleNameWidth(50, 80, 40));
}

fn titlePart(text: []const u8, width: f32) void {
    var buf: [64]u8 = undefined;
    const shown = tracks.fitLabel(text, width, &buf);
    widgets.sectionTitle(shown, theme.modulation);
    if (shown.ptr != text.ptr and zgui.isItemHovered(.{}) and zgui.beginTooltip()) {
        zgui.pushTextWrapPos(480);
        zgui.textUnformatted(text);
        zgui.popTextWrapPos();
        zgui.endTooltip();
    }
}

fn drawEmptyState() void {
    _ = widgets.emptyState(.{
        .id = "automation-empty",
        .title = "NO CLIP SELECTED",
        .explanation = "Automation lives on arrangement clips.",
        .shortcut = "Stamp a clip, then press a",
        .accent = theme.modulation,
    });
}

/// Follow Tab and picker selection, leaving a manually scrolled strip alone
/// until the target or the available width changes.
var previous_target: ?automation_ed.AutomationFocus = null;
var previous_width: f32 = 0;

fn targetScroll(current: f32, width: f32, left: f32, right: f32) f32 {
    if (left < 0) return @max(0, current + left);
    if (right > width) return current + right - width;
    return current;
}

test "automation target scrolling reveals the whole active tab and holds visible tabs still" {
    try std.testing.expectEqual(80, targetScroll(0, 680, 658, 760));
    try std.testing.expectEqual(50, targetScroll(80, 680, -30, 50));
    try std.testing.expectEqual(50, targetScroll(50, 680, 0, 680));
    try std.testing.expectEqual(0, targetScroll(50, 680, -51, 30));
}

fn drawTargetStrip(app: anytype, clip: *ws.Clip) void {
    const open = widgets.beginCard("automation-targets", 0, 0);
    defer widgets.endCard();
    if (!open) return;
    widgets.sectionTitle("CURVE", theme.modulation);

    const focus = app.core.automation_focus;
    const pair_w = zgui.calcTextSize("GAIN", .{})[0] + zgui.calcTextSize("PAN", .{})[0] + 4 * style.space_sm;
    const chosen: usize = switch (focus) {
        .gain => 0,
        .pan => 1,
        .synth_param => 2,
    };
    if (widgets.segmentedBox("##mix-target", &.{ "GAIN", "PAN" }, chosen, theme.modulation, false, pair_w, 0)) |index|
        app.core.automation_focus = if (index == 0) .gain else .pan;

    // Keep the add action reachable even with dozens of instrument or FX
    // lanes. Only the named tabs between the fixed controls need to scroll.
    const lanes = clip.automation.synth_params.items;
    const extra = focus == .synth_param and clip.automation.findSynthParam(focus.synth_param.instance_id, focus.synth_param.param_id) == null;
    if (lanes.len > 0 or extra) {
        zgui.sameLine(.{ .spacing = style.space_sm });
        const frame = zgui.getFrameHeight();
        const add_w = frame + 2 * style.space_sm;
        const width = @max(1, zgui.getContentRegionAvail()[0] - add_w - style.space_sm);
        const height = frame + zgui.getStyle().scrollbar_size;
        if (zgui.beginChild("automation-params", .{ .w = width, .h = height, .window_flags = .{ .horizontal_scrollbar = true } })) {
            const reveal = zgui.isWindowAppearing() or previous_width != width or previous_target == null or !std.meta.eql(previous_target.?, focus);
            previous_target = focus;
            previous_width = width;
            for (lanes, 0..) |lane, i| {
                const target: automation_ed.SynthParamTarget = .{ .instance_id = lane.instance_id, .param_id = lane.param_id };
                drawTargetButton(app, target, i, reveal);
            }
            // Focused from the last clip, with no points here yet.
            if (extra) drawTargetButton(app, focus.synth_param, lanes.len, reveal);
        }
        zgui.endChild();
    }
    zgui.sameLine(.{ .spacing = style.space_sm });
    const disabled = !automation_ed.hasPickerParams(&app.core);
    zgui.beginDisabled(.{ .disabled = disabled });
    if (widgets.iconButton(icons.plus ++ "##automation-param", if (disabled) "" else "Add automation parameter  p"))
        app.core.handleKey(.{ .char = 'p' }, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds);
    zgui.endDisabled();
    if (disabled and zgui.isItemHovered(.{ .allow_when_disabled = true, .for_tooltip = true }) and zgui.beginTooltip()) {
        zgui.textUnformatted("No automatable parameters on this track");
        zgui.endTooltip();
    }
}

fn visibleTab(x: f32, w: f32, viewport: f32) [2]f32 {
    const left = @max(0, x);
    return .{ left, @max(0, @min(x + w, viewport) - left) };
}

test "partly scrolled automation tabs fit their captions inside either edge" {
    try std.testing.expectEqual([2]f32{ 0, 5 }, visibleTab(-75, 80, 680));
    try std.testing.expectEqual([2]f32{ 640, 40 }, visibleTab(640, 80, 680));
    try std.testing.expectEqual([2]f32{ 140, 80 }, visibleTab(140, 80, 680));
    try std.testing.expectEqual(0, visibleTab(-80, 80, 680)[1]);
    try std.testing.expectEqual(0, visibleTab(681, 80, 680)[1]);
}

fn drawTargetButton(app: anytype, target: automation_ed.SynthParamTarget, index: usize, reveal: bool) void {
    if (index > 0) zgui.sameLine(.{ .spacing = style.space_xs });
    zgui.pushIntId(@intCast(index));
    defer zgui.popId();
    var target_buf: [320]u8 = undefined;
    const text = automation_ed.targetLabel(&app.core, target, &target_buf);
    const viewport = zgui.getWindowWidth();
    const padding = 2 * zgui.getStyle().frame_padding[0];
    const width = @min(viewport, zgui.calcTextSize(text, .{})[0] + padding);
    const pos = zgui.getCursorScreenPos();
    const origin = zgui.getWindowPos()[0];
    const x = pos[0] - origin;
    const active = app.core.automation_focus == .synth_param and std.meta.eql(app.core.automation_focus.synth_param, target);
    if (active and reveal) {
        const scroll_x = zgui.getScrollX();
        const next = targetScroll(scroll_x, viewport, x, x + width);
        if (next != scroll_x) zgui.setScrollX(next);
    }
    // Fit only the visible slice, but keep the full width in the scroll
    // layout so an ellipsis never moves the next tab or the scrollbar.
    const left, const visible = visibleTab(x, width, viewport);
    defer if (visible < width) {
        zgui.setCursorScreenPos(pos);
        zgui.dummy(.{ .w = width, .h = zgui.getFrameHeight() });
    };
    if (visible <= padding) return;
    var fitted: [256]u8 = undefined;
    const name = tracks.fitLabel(text, visible - padding, &fitted);
    if (name.len == 0) return;
    var buf: [288]u8 = undefined;
    const label = std.fmt.bufPrintZ(&buf, "{s}##automation-target", .{name}) catch unreachable;
    if (left != x) zgui.setCursorScreenPos(.{ origin + left, pos[1] });
    if (widgets.choiceButton(label, active, theme.modulation, .{ .w = visible })) app.core.automation_focus = .{ .synth_param = target };
    if (zgui.isItemHovered(.{})) {
        zgui.setMouseCursor(.hand);
        if (name.ptr != text.ptr and zgui.beginTooltip()) {
            zgui.textUnformatted(text);
            zgui.endTooltip();
        }
    }
}

/// Point in `points` (if any) sitting within a half-step of the cursor
/// beat - drives the curve widget's focus ring so the keyboard cursor and
/// the mouse-draggable nodes stay visually in sync.
fn focusedPointIndex(app: anytype, points: []const ws.dsp.automation.AutomationPoint) ?usize {
    const cursor_beat = @as(f64, @floatFromInt(app.core.automation_cursor_step)) * 0.25;
    for (points, 0..) |p, i| if (@abs(p.beat - cursor_beat) < 0.125) return i;
    return null;
}

fn axisInset(widest: f32) f32 {
    // Leave room for the hit circle at beat zero as well as the label.
    return @max(58, style.space_sm + widest + style.space_md);
}

fn readoutPosition(cursor: [2]f32, size: [2]f32, start: [2]f32, end: [2]f32) [2]f32 {
    const gap = style.space_sm + 2;
    const right = cursor[0] + gap;
    const above = cursor[1] - size[1] - gap;
    const x = if (right + size[0] <= end[0]) right else cursor[0] - gap - size[0];
    const y = if (above >= start[1]) above else cursor[1] + gap;
    return .{ @max(start[0], x), @min(end[1] - size[1], y) };
}

test "automation labels clear the first node and wide readouts stay inside both ends" {
    try std.testing.expectEqual(58, axisInset(22));
    try std.testing.expectEqual(84, axisInset(60));
    const start = [2]f32{ 100, 200 };
    const end = [2]f32{ 920, 480 };
    const size = [2]f32{ 184, 22 };
    for ([_]f32{ start[0], end[0], end[0] - size[0] }) |x| {
        for ([_]f32{ start[1], end[1] }) |y| {
            const pos = readoutPosition(.{ x, y }, size, start, end);
            try std.testing.expect(pos[0] >= start[0] and pos[0] + size[0] <= end[0]);
            try std.testing.expect(pos[1] >= start[1] and pos[1] + size[1] <= end[1]);
            try std.testing.expect(pos[0] > x or pos[0] + size[0] < x);
        }
    }
}

fn drawCurve(app: anytype, clip: *ws.Clip, length_beats: f32, value_range: [2]f32, playhead: ?f64) void {
    const width = zgui.getContentRegionAvail()[0];
    const height: f32 = pane_fit.height(180);
    const origin = zgui.getCursorScreenPos();
    const draw_list = zgui.getWindowDrawList();
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + width, origin[1] + height }, .col = color(theme.bg0), .rounding = style.panel_rounding });

    const target = app.core.automation_focus;
    var tick_bufs: [5][48]u8 = undefined;
    var labels: [5][]const u8 = undefined;
    var widest: f32 = 0;
    for (&labels, &tick_bufs, 0..) |*label, *buf, i| {
        const fraction = @as(f32, @floatFromInt(i)) / 4;
        const value = value_range[1] - fraction * (value_range[1] - value_range[0]);
        label.* = if (target == .gain)
            std.fmt.bufPrint(buf, "{d:.0}", .{value}) catch ""
        else
            std.fmt.bufPrint(buf, "{d:.2}", .{value}) catch "";
        widest = @max(widest, zgui.calcTextSize(label.*, .{})[0]);
    }
    const inset = axisInset(widest);
    const plot_origin = [2]f32{ origin[0] + inset, origin[1] + 14 };
    const plot_size = [2]f32{ @max(1, width - inset - 14), height - 42 };
    const plot_end = [2]f32{ plot_origin[0] + plot_size[0], plot_origin[1] + plot_size[1] };

    // Put the ruler, grid and frame behind the transparent curve.
    // In front they break the trace and cut straight through its nodes.
    const grid = barGrid(&app.core.session.project);
    const length_units = length_beats * @as(f32, @floatFromInt(grid.per_quarter));
    const grid_strides = beatGridStrides(length_units, plot_size[0]);
    const line_stride = grid_strides[0];
    const label_stride = grid_strides[1];
    const last_unit: u32 = @intFromFloat(@floor(length_units));
    var label_end = plot_origin[0] - style.space_sm;
    for (0..last_unit / line_stride + 1) |line_index| {
        const unit: u32 = @intCast(line_index * line_stride);
        const bar_line = unit % grid.per_bar == 0;
        const quarter = unit % grid.per_quarter == 0;
        if (!bar_line and !quarter) continue;
        const x = plot_origin[0] + @as(f32, @floatFromInt(unit)) / length_units * plot_size[0];
        draw_list.addLine(.{ .p1 = .{ x, plot_origin[1] }, .p2 = .{ x, plot_end[1] }, .col = color(if (bar_line) theme.bg5 else theme.line), .thickness = if (bar_line) 1.5 else 1 });
        if (quarter and unit % label_stride == 0) {
            var buf: [16]u8 = undefined;
            const label = std.fmt.bufPrint(&buf, "{d}", .{unit / grid.per_quarter + 1}) catch unreachable;
            const label_w = zgui.calcTextSize(label, .{})[0];
            const left = @min(x + style.space_xs, origin[0] + width - style.space_xs - label_w);
            if (left < label_end + style.space_sm) continue;
            draw_list.addText(.{ left, plot_end[1] + 7 }, color(if (bar_line) theme.fg2 else theme.fg3), "{s}", .{label});
            label_end = left + label_w;
        }
    }
    for (1..4) |i| {
        const fraction = @as(f32, @floatFromInt(i)) / 4;
        const y = plot_origin[1] + plot_size[1] * fraction;
        draw_list.addLine(.{ .p1 = .{ plot_origin[0], y }, .p2 = .{ plot_end[0], y }, .col = color(theme.line), .thickness = 1 });
    }
    for (labels, 0..) |label, i| {
        const fraction = @as(f32, @floatFromInt(i)) / 4;
        const y = plot_origin[1] + plot_size[1] * fraction;
        draw_list.addText(.{ origin[0] + style.space_sm, y - zgui.getTextLineHeight() / 2 }, color(theme.fg3), "{s}", .{label});
    }
    if (value_range[0] < 0 and value_range[1] > 0) {
        const zero = curvePoint(plot_origin, plot_size, 0, 0, length_beats, value_range);
        draw_list.addLine(.{ .p1 = .{ plot_origin[0], zero[1] }, .p2 = .{ plot_end[0], zero[1] }, .col = color(.{ theme.fg3[0], theme.fg3[1], theme.fg3[2], 0.45 }), .thickness = 1.5 });
    }

    const rest = automation_ed.restValue(&app.core, target);
    if (rest) |value| {
        const y = curvePoint(plot_origin, plot_size, 0, value, length_beats, value_range)[1];
        const ink = color(.{ theme.rhythm[0], theme.rhythm[1], theme.rhythm[2], 0.7 });
        var x = plot_origin[0];
        while (x < plot_end[0]) : (x += 9) draw_list.addLine(.{ .p1 = .{ x, y }, .p2 = .{ @min(x + 5, plot_end[0]), y }, .col = ink, .thickness = 1.5 });
    }

    if (app.core.modal.mode == .visual) {
        const anchor = app.core.automation_visual_anchor orelse app.core.automation_cursor_step;
        const lo = @min(anchor, app.core.automation_cursor_step);
        const hi = @max(anchor, app.core.automation_cursor_step) + 1;
        const x1 = plot_origin[0] + @as(f32, @floatFromInt(lo)) * 0.25 / length_beats * plot_size[0];
        const x2 = plot_origin[0] + @as(f32, @floatFromInt(hi)) * 0.25 / length_beats * plot_size[0];
        draw_list.addRectFilled(.{ .pmin = .{ x1, plot_origin[1] }, .pmax = .{ @min(x2, plot_end[0]), plot_end[1] }, .col = color(.{ theme.rhythm[0], theme.rhythm[1], theme.rhythm[2], 0.12 }) });
    }

    draw_list.addRect(.{ .pmin = plot_origin, .pmax = plot_end, .col = color(theme.bg5), .rounding = style.panel_rounding, .thickness = 1 });

    const points = automation_ed.curvePointsConst(clip, target);
    var trace_buf: [512]f32 = undefined;
    const trace: ?[]const f32 = for (&trace_buf, 0..) |*value, i| {
        const beat = @as(f64, @floatFromInt(i)) / (trace_buf.len - 1) * length_beats;
        value.* = automation_ed.curveValue(&app.core, clip, target, beat) orelse break null;
    } else &trace_buf;
    zgui.setCursorScreenPos(plot_origin);
    const curve_result = widgets.curveEditor("automation-curve", .{
        .points = points,
        .trace = trace,
        // This view draws its own axes, cursor and rules over the same rect;
        // the widget's own well would inset the curve against them.
        .transparent = true,
        .beat_hi = length_beats,
        .value_lo = value_range[0],
        .value_hi = value_range[1],
        .snap_beats = 0.25,
        .accent = theme.modulation,
        .focused_index = focusedPointIndex(app, points),
        .width = plot_size[0],
        .height = plot_size[1],
    });
    if (curve_result.moved) |m| {
        recordAutomationGesture(app);
        const lane = editablePoints(app, clip) orelse return;
        lane.*[m.index].beat = m.beat;
        lane.*[m.index].value = m.value;
        app.core.automation_cursor_step = @intFromFloat(@round(m.beat * 4));
        app.core.dirty = true;
    }
    if (curve_result.inserted) |ins| {
        app.core.automation_cursor_step = @intFromFloat(@round(ins.beat * 4));
        setPointAt(app, clip, ins.beat, ins.value);
    }
    if (curve_result.removed) |beat| {
        recordAutomationGesture(app);
        const lane = editablePoints(app, clip) orelse return;
        if (ws.dsp.automation.removePoint(app.core.allocator, lane, beat) catch {
            app.core.setStatus("automation edit failed (out of memory)", .{});
            return;
        }) {
            app.core.dirty = true;
        }
    }
    if (curve_result.activated_index) |i| {
        const now = automation_ed.curvePointsConst(clip, target);
        if (i < now.len) app.core.automation_cursor_step = @intFromFloat(@round(now[i].beat * 4));
    }

    // The widget above only reserved plot_size's worth of layout space
    // (it doesn't know about this view's outer margins) - reserve the rest
    // so whatever draws after drawCurve starts below the full chrome, not
    // wherever the widget's own cursor landed.
    zgui.setCursorScreenPos(origin);
    zgui.dummy(.{ .w = width, .h = height });

    if (playhead) |beat| {
        const x = plot_origin[0] + @as(f32, @floatCast(beat)) / length_beats * plot_size[0];
        plot.timeHead(draw_list, x, plot_origin[1], plot_end[1]);
    }

    // The curve line/nodes themselves are drawn by widgets.curveEditor
    // above; just the keyboard-cursor readout (a separate notion from
    // "a node is focused" - the cursor can sit between points) draws here.
    const cursor_beat = @as(f32, @floatFromInt(app.core.automation_cursor_step)) * 0.25;
    const cursor_value = automation_ed.curveValue(&app.core, clip, target, cursor_beat) orelse rest orelse 0;
    const cursor = curvePoint(plot_origin, plot_size, cursor_beat, cursor_value, length_beats, value_range);
    const stored_point = focusedPointIndex(app, automation_ed.curvePointsConst(clip, target)) != null;
    draw_list.addLine(.{ .p1 = .{ cursor[0], plot_origin[1] }, .p2 = .{ cursor[0], plot_end[1] }, .col = color(theme.focus), .thickness = 2 });
    draw_list.addLine(.{ .p1 = .{ plot_origin[0], cursor[1] }, .p2 = .{ plot_end[0], cursor[1] }, .col = color(.{ theme.focus[0], theme.focus[1], theme.focus[2], 0.48 }), .thickness = 1 });
    if (stored_point) {
        draw_list.addCircleFilled(.{ .p = cursor, .r = 5, .col = color(theme.focus) });
    } else {
        draw_list.addLine(.{ .p1 = .{ cursor[0] - 5, cursor[1] }, .p2 = .{ cursor[0] + 5, cursor[1] }, .col = color(theme.focus), .thickness = 2 });
        draw_list.addLine(.{ .p1 = .{ cursor[0], cursor[1] - 5 }, .p2 = .{ cursor[0], cursor[1] + 5 }, .col = color(theme.focus), .thickness = 2 });
    }
    widgets.focusRing(draw_list, cursor, 5, theme.focus);
    var buf: [96]u8 = undefined;
    const readout = std.fmt.bufPrint(&buf, "{s}{d:.2}  {d:.2}", .{ if (stored_point) "" else "INSERT  ", cursor_beat, cursor_value }) catch unreachable;
    const text_size = zgui.calcTextSize(readout, .{});
    const badge_size = [2]f32{ text_size[0] + 2 * style.space_sm, text_size[1] + 4 };
    const badge = readoutPosition(cursor, badge_size, plot_origin, plot_end);
    const badge_end = [2]f32{ badge[0] + badge_size[0], badge[1] + badge_size[1] };
    draw_list.addRectFilled(.{ .pmin = badge, .pmax = badge_end, .col = color(theme.bg4), .rounding = style.item_rounding });
    draw_list.addText(.{ badge[0] + style.space_sm, badge[1] + 2 }, color(if (stored_point) theme.fg0 else theme.fg1), "{s}", .{readout});
    if (rest) |value| {
        const y = curvePoint(plot_origin, plot_size, 0, value, length_beats, value_range)[1];
        const label = if (target == .gain) "FADER" else "KNOB";
        const size = zgui.calcTextSize(label, .{});
        const top = if (y - size[1] - 2 < plot_origin[1]) y + 2 else y - size[1] - 2;
        const right = plot_end[0] - size[0] - style.space_sm;
        const overlap = badge_end[0] > right and badge_end[1] > top and badge[1] < top + size[1];
        const x = if (overlap) plot_origin[0] + 2 * style.space_md else right;
        draw_list.addText(.{ x, top }, color(theme.rhythm), "{s}", .{label});
    }
}

fn barGrid(project: *const ws.Project) struct { per_bar: u32, per_quarter: u32 } {
    // The ruler labels quarters, but a 7/8 bar also needs a line between two labels.
    const ticks = @max(1, ws.time_grid.barTicks(@max(project.beats_per_bar, 1), project.meter_denominator));
    const unit = std.math.gcd(ticks, ws.time_grid.ticks_per_beat);
    return .{ .per_bar = ticks / unit, .per_quarter = ws.time_grid.ticks_per_beat / unit };
}

test "GUI automation grid accents whole and fractional bars in quarter-note time" {
    var project = ws.Project.init(std.testing.allocator);
    defer project.deinit();
    project.beats_per_bar = 6;
    project.meter_denominator = 8;
    var grid = barGrid(&project);
    try std.testing.expectEqual(3 * grid.per_quarter, grid.per_bar);
    project.beats_per_bar = 7;
    grid = barGrid(&project);
    try std.testing.expectEqual(7, grid.per_bar);
    try std.testing.expectEqual(2, grid.per_quarter);
    project.beats_per_bar = 3;
    project.meter_denominator = 2;
    grid = barGrid(&project);
    try std.testing.expectEqual(6 * grid.per_quarter, grid.per_bar);
}

fn beatGridStrides(units: f32, width: f32) [2]u32 {
    const line_stride = @max(1, @as(u32, @intFromFloat(@ceil(units * 4 / @max(width, 4)))));
    const min_label_stride = @max(1, @as(u32, @intFromFloat(@ceil(units * 58 / @max(width, 58)))));
    const label_stride = (std.math.divCeil(u32, min_label_stride, line_stride) catch unreachable) * line_stride;
    return .{ line_stride, label_stride };
}

fn curvePoint(origin: [2]f32, size: [2]f32, beat: f32, value: f32, length_beats: f32, value_range: [2]f32) [2]f32 {
    const x_norm = std.math.clamp(beat / length_beats, 0, 1);
    const y_norm = std.math.clamp((value - value_range[0]) / (value_range[1] - value_range[0]), 0, 1);
    return .{ origin[0] + x_norm * size[0], origin[1] + (1.0 - y_norm) * size[1] };
}

/// The curve's own footer: point count plus the two mouse gestures the
/// curve widget answers to. Beat/value for the cursor are already on the
/// curve's readout badge, and setting/deleting a point is the click and
/// double-click right there, so there is no second editor panel.
fn drawEditor(points: []const ws.dsp.automation.AutomationPoint) void {
    zgui.textColored(theme.fg2, "{d} point{s}", .{ points.len, if (points.len == 1) "" else "s" });
    zgui.sameLine(.{});
    widgets.hoverHelp("Click to add; double-click to delete");
}

fn editablePoints(app: anytype, clip: *ws.Clip) ?*[]ws.dsp.automation.AutomationPoint {
    return automation_ed.curvePoints(&app.core, clip, app.core.automation_focus) catch {
        app.core.setStatus("automation edit failed (out of memory)", .{});
        return null;
    };
}

fn setPointAt(app: anytype, clip: *ws.Clip, beat: f64, value: f32) void {
    recordAutomationGesture(app);
    const lane = editablePoints(app, clip) orelse return;
    ws.dsp.automation.setPoint(app.core.allocator, lane, beat, value) catch {
        app.core.setStatus("automation edit failed (out of memory)", .{});
        return;
    };
    app.core.dirty = true;
}

pub fn recordAutomationGesture(app: anytype) void {
    if (app.automation_edit_active) return;
    history.recordLane(&app.core, app.core.automation_track);
    app.automation_edit_active = true;
}

fn pickerNameRoom(width: f32, heading: f32, suffix: f32) f32 {
    // Leave the heading, quoted track name and filter count on one line.
    const gap = if (suffix > 0) style.space_md + style.space_sm else 0;
    return @max(0, width - heading - style.space_sm - suffix - gap);
}

test "automation picker reserves the filter and match count before fitting the track" {
    try std.testing.expectEqual(636, pickerNameRoom(844, 200, 0));
    try std.testing.expectEqual(469, pickerNameRoom(844, 200, 143));
    try std.testing.expectEqual(0, pickerNameRoom(300, 200, 143));
}

fn paramHeader(width: f32, name: []const u8, matches: usize, filter: []const u8) void {
    const title = icons.param ++ "  AUTOMATE PARAM";
    style.pushFont(.display);
    const title_w = zgui.calcTextSize(title, .{})[0];
    style.popFont();
    var match_buf: [40]u8 = undefined;
    const count = std.fmt.bufPrint(&match_buf, "/{d} match{s}", .{ matches, if (matches == 1) "" else "es" }) catch unreachable;
    const suffix = if (filter.len == 0) 0 else zgui.calcTextSize(count, .{})[0];
    const room = pickerNameRoom(width, title_w, suffix) - zgui.calcTextSize("\"\"", .{})[0];
    var query_buf: [256]u8 = undefined;
    var name_buf: [256]u8 = undefined;
    const query = tracks.fitLabel(filter, room - style.space_md, &query_buf);
    const target = tracks.fitLabel(name, room - zgui.calcTextSize(query, .{})[0], &name_buf);
    picker.header(theme.focus, title, target, "", matches, query);
}

pub fn drawParamPicker(app: anytype) void {
    const params = app.core.automation_picker.params;
    const filter = automation_ed.activeParamFilter(&app.core);
    const rows = automation_ed.paramDisplayRows(&app.core);
    const width = picker.overlayWidth();
    const clip = automation_ed.currentClip(&app.core);
    var match_count: usize = 0;
    for (rows) |row| {
        if (row == .param) match_count += 1;
    }
    paramHeader(width, app.core.pickerTargetName(), match_count, filter);
    zgui.spacing();
    if (match_count == 0) {
        zgui.pushTextWrapPos(0);
        defer zgui.popTextWrapPos();
        picker.emptyRow(filter.len > 0, filter, "No parameters");
        return;
    }
    for (rows) |row| switch (row) {
        .header => |name| {
            zgui.spacing();
            picker.groupHeader(name, "");
        },
        .param => |i| {
            const p = params[i];
            const selected = app.core.automation_param_cursor == i;
            var id_buf: [48]u8 = undefined;
            const id = std.fmt.bufPrintZ(&id_buf, "automation-param-{d}", .{i}) catch continue;
            const origin = zgui.getCursorScreenPos();
            const clicked = zgui.invisibleButton(id, .{ .w = width, .h = 36 });
            widgets.copyContext(p.label);
            scroll.noteFocusRow(selected, origin[1], 36);
            const hovered = zgui.isItemHovered(.{});
            const draw_list = zgui.getWindowDrawList();
            picker.rowSurface(draw_list, origin, .{ width, 36 }, selected, hovered, theme.focus);
            // Same dot the TUI puts on params the clip already automates -
            // without it there's no telling which rows would add a lane and
            // which would only jump to one.
            const has_lane = if (clip) |c| c.automation.findSynthParam(p.target.instance_id, p.target.param_id) != null else false;
            const y = origin[1] + (36 - zgui.getTextLineHeight()) / 2;
            if (has_lane) draw_list.addText(.{ origin[0] + 12, y }, color(theme.modulation), "\u{2022}", .{});
            var range_buf: [48]u8 = undefined;
            const range = compactParamRange(&range_buf, p.label, p.range);
            const range_width = zgui.calcTextSize(range, .{})[0];
            const range_x = origin[0] + width - range_width - 12;
            const name_x = origin[0] + 26;
            var name_buf: [256]u8 = undefined;
            const name = tracks.fitLabel(p.label, range_x - name_x - style.space_md, &name_buf);
            picker.drawFuzzyLabel(draw_list, .{ name_x, y }, name, filter, if (selected) theme.fg0 else theme.fg1);
            draw_list.addText(.{ range_x, y }, color(theme.fg2), "{s}", .{range});
            if (hovered) {
                zgui.setMouseCursor(.hand);
                if (name.ptr != p.label.ptr and zgui.beginTooltip()) {
                    zgui.pushTextWrapPos(480);
                    zgui.textUnformatted(p.label);
                    zgui.popTextWrapPos();
                    zgui.endTooltip();
                }
            }
            if (clicked) {
                app.core.clickAutomationParamPickerItem(i, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds);
            }
        },
    };
}

fn compactParamRange(buf: []u8, label: []const u8, range: [2]f32) []const u8 {
    if (range[0] >= 0 and range[1] <= 1) {
        return std.fmt.bufPrint(buf, "{d:.0} .. {d:.0}%", .{ range[0] * 100, range[1] * 100 }) catch "";
    }
    const unit: []const u8 = if (containsAny(label, &.{ "DETUNE", "PITCH / fine" }))
        " ct"
    else if (containsAny(label, &.{ "SEMI", "PITCH" }))
        " st"
    else if (containsAny(label, &.{ "FREQ", "CUTOFF", "XOVER", "SHIFT" }))
        " Hz"
    else if (containsAny(label, &.{ "THRESH", "MAKEUP", "EQ LO GAIN", "EQ MID GAIN", "EQ HI GAIN", "GAIN IN", "GAIN OUT" }))
        " dB"
    else
        "";
    return std.fmt.bufPrint(buf, "{d:.2} .. {d:.2}{s}", .{ range[0], range[1], unit }) catch "";
}

fn containsAny(label: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (std.ascii.indexOfIgnoreCase(label, needle) != null) return true;
    }
    return false;
}

test "curvePoint maps the lane's corners and clamps past them" {
    const testing = std.testing;
    const origin = [2]f32{ 40, 80 };
    const size = [2]f32{ 400, 200 };
    const range = [2]f32{ -12, 12 };

    // Beat 0 at the left, the lane's last beat at the right; the value axis is
    // inverted (a high value draws near the top).
    const low = curvePoint(origin, size, 0, range[0], 16, range);
    try testing.expectApproxEqAbs(origin[0], low[0], 0.01);
    try testing.expectApproxEqAbs(origin[1] + size[1], low[1], 0.01);
    const high = curvePoint(origin, size, 16, range[1], 16, range);
    try testing.expectApproxEqAbs(origin[0] + size[0], high[0], 0.01);
    try testing.expectApproxEqAbs(origin[1], high[1], 0.01);
    const mid = curvePoint(origin, size, 8, 0, 16, range);
    try testing.expectApproxEqAbs(origin[0] + size[0] / 2, mid[0], 0.01);
    try testing.expectApproxEqAbs(origin[1] + size[1] / 2, mid[1], 0.01);

    // A point past the lane's length (a clip shortened under it) stays on the
    // widget instead of drawing off into the next panel.
    const past = curvePoint(origin, size, 99, 999, 16, range);
    try testing.expectApproxEqAbs(origin[0] + size[0], past[0], 0.01);
    try testing.expectApproxEqAbs(origin[1], past[1], 0.01);
}

test "beat grid bounds the longest automation clip in a narrow pane" {
    // At 1/32 a ruler can have eight units per quarter.
    const units = @as(f32, @floatCast(ws.time_grid.tickToBeat(std.math.maxInt(u32)))) * 8;
    const stride = beatGridStrides(units, 1);
    try std.testing.expectEqual(@as(u32, @intFromFloat(units)), stride[0]);
    try std.testing.expectEqual(stride[0], stride[1]);
}

test "beat grid bounds work for long clips" {
    try std.testing.expectEqual([2]u32{ 1, 2 }, beatGridStrides(16, 800));
    try std.testing.expectEqual([2]u32{ 4000, 60_000 }, beatGridStrides(1_000_000, 1000));
}

test "automation picker shows pitch shifter ranges in semitones and cents" {
    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("-24.00 .. 24.00 st", compactParamRange(&buf, "FX 2 PITCH / shift", .{ -24, 24 }));
    try std.testing.expectEqualStrings("-100.00 .. 100.00 ct", compactParamRange(&buf, "FX 2 PITCH / fine", .{ -100, 100 }));
    try std.testing.expectEqualStrings("-2000.00 .. 2000.00 Hz", compactParamRange(&buf, "FX 3 FREQ SHIFT / shift", .{ -2000, 2000 }));
}

test "compactParamRange labels the unit the param's name implies" {
    const testing = std.testing;
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("0 .. 100%", compactParamRange(&buf, "MIX", .{ 0, 1 }));
    try testing.expectEqualStrings("20.00 .. 20000.00 Hz", compactParamRange(&buf, "FILTER CUTOFF", .{ 20, 20_000 }));
    try testing.expectEqualStrings("-24.00 .. 24.00 st", compactParamRange(&buf, "PITCH SEMI", .{ -24, 24 }));
    try testing.expectEqualStrings("-50.00 .. 50.00 ct", compactParamRange(&buf, "DETUNE", .{ -50, 50 }));
    try testing.expectEqualStrings("-60.00 .. 0.00 dB", compactParamRange(&buf, "COMP THRESH", .{ -60, 0 }));
    try testing.expectEqualStrings("1.00 .. 8.00", compactParamRange(&buf, "VOICES", .{ 1, 8 }));
}
