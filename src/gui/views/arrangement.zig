//! Song-mode arrangement timeline: lanes per track, clip blocks with note or
//! pattern previews, bar ruler, visual-range highlight, and click-to-place.

const std = @import("std");
const ws = @import("wstudio");
const icons = @import("../../ui/icons.zig");
const gui_style = @import("../style.zig");
const widgets = @import("../widgets.zig");
const zgui = @import("zgui");
const shared_step_grid = @import("../../ui/editors/step_grid.zig");
const scroll = @import("../scroll.zig");
const automation_ed = @import("../../ui/editors/automation.zig");
const history = @import("../../ui/history.zig");
const waveform = @import("../../ui/waveform.zig");
const plot = @import("../plot.zig");
const tracks = @import("tracks.zig");
const commands = @import("../../ui/commands.zig");

const color = gui_style.color;
const theme = &gui_style.palette;

pub const ClipSelection = struct {
    track: usize,
    clip: usize,
    start_tick: u32,
    layer: u8 = 0,
    hit_tick: ?u32 = null,
    knob_drag: bool = false,
    rack: *ws.Rack,
};
/// `copy` is decided when the drag starts, not when it ends: holding the
/// modifier is what turns a move into a duplicate, and releasing it midway
/// through a drag should not silently change what the gesture does.
pub const ClipDrag = struct { selection: ClipSelection, target_tick: u32, grab_offset_tick: u32, copy: bool = false };

/// Whether the selection still points at an audio clip - checked before the
/// layout reserves inspector height, which happens a frame before the
/// inspector itself draws.
fn selectedClipIsAudio(app: anytype, selection: ClipSelection) bool {
    if (!clipSelectionValid(&app.core.session, selection)) return false;
    return app.core.session.arrangement.lanes.items[selection.track].clips.items[selection.clip].content == .audio;
}

fn clipSelectionValid(session: *const ws.Session, selection: ClipSelection) bool {
    if (selection.track >= session.racks.items.len or session.racks.items[selection.track] != selection.rack) return false;
    const arrangement = &session.arrangement;
    if (selection.track >= arrangement.lanes.items.len) return false;
    const clips = arrangement.lanes.items[selection.track].clips.items;
    return selection.clip < clips.len and clips[selection.clip].start_tick == selection.start_tick and clips[selection.clip].layer == selection.layer;
}

/// Width of a fade ramp on a clip `clip_w` pixels wide. Fades are counted in
/// timeline frames from the clip's edge (see `audio/engine.zig`'s region
/// mixing), so they scale against the clip's frame span; one longer than the
/// clip itself covers the whole box rather than running past it.
fn fadeWidthPx(fade_frames: u64, clip_frames: u64, clip_w: f32) f32 {
    if (fade_frames == 0 or clip_frames == 0) return 0;
    return @min(clip_w, clip_w * @as(f32, @floatFromInt(fade_frames)) / @as(f32, @floatFromInt(clip_frames)));
}

test "a fade covers its share of the clip and never more than all of it" {
    try std.testing.expectApproxEqAbs(@as(f32, 50), fadeWidthPx(24_000, 48_000, 100), 1e-4);
    try std.testing.expectEqual(@as(f32, 100), fadeWidthPx(96_000, 48_000, 100));
    try std.testing.expectEqual(@as(f32, 0), fadeWidthPx(0, 48_000, 100));
    try std.testing.expectEqual(@as(f32, 0), fadeWidthPx(24_000, 0, 100));
}

/// Peak overview of the region's own slice of its source, drawn across the
/// clip box. Falls back to the flat centre line this view drew before when
/// the source is missing (a project can outlive the file it imported).
fn drawClipWaveform(
    proj: *const ws.Project,
    draw_list: anytype,
    region: anytype,
    x0: f32,
    x1: f32,
    mid_y: f32,
    half_h: f32,
    ink: [4]f32,
) void {
    const line_col = color(.{ ink[0], ink[1], ink[2], 0.72 });
    const width = x1 - x0 - 10;
    const source = proj.audioSource(region.source_id);
    const slice: []const f32 = if (source) |s| blk: {
        const channels = @max(s.channel_count, 1);
        const lo = @min(region.source_start_frame *| channels, s.samples.len);
        const hi = @min(lo +| region.source_length_frames *| channels, s.samples.len);
        break :blk s.samples[@intCast(lo)..@intCast(hi)];
    } else &.{};
    if (width < 2 or slice.len == 0) {
        draw_list.addLine(.{ .p1 = .{ x0 + 5, mid_y }, .p2 = .{ x1 - 5, mid_y }, .col = line_col, .thickness = 2 });
        return;
    }
    var peaks: [512]f32 = undefined;
    const columns = @min(peaks.len, @as(usize, @intFromFloat(width)));
    waveform.peakBucketsSampled(slice, peaks[0..columns], 64);
    // Reversed playback mirrors what is heard, so mirror the overview too.
    if (region.reverse) std.mem.reverse(f32, peaks[0..columns]);
    var wave = plot.Wave.begin(draw_list, mid_y);
    for (peaks[0..columns], 0..) |peak, i| {
        const x = x0 + 5 + width * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(columns));
        const h = @max(1, peak * half_h * 0.9);
        wave.column(x, width / @as(f32, @floatFromInt(columns)), h, ink);
    }
}

fn laneHeader(right: f32, mute_w: f32, solo_w: f32) struct { name_end: f32, mute: f32, solo: f32 } {
    const solo = right - gui_style.space_sm - solo_w;
    const mute = solo - (if (solo_w > 0) gui_style.space_xs else 0) - mute_w;
    return .{ .name_end = mute - (if (mute_w > 0) gui_style.space_xs else 0), .mute = mute, .solo = solo };
}

test "arrangement lane names yield only to the badges in use" {
    const full = laneHeader(148, 0, 0);
    try std.testing.expectEqual(140, full.name_end);
    try std.testing.expectEqual(128, laneHeader(148, 8, 0).name_end);
    try std.testing.expectEqual(129, laneHeader(148, 0, 7).name_end);
    const both = laneHeader(148, 8, 7);
    try std.testing.expectEqual(both.name_end + gui_style.space_xs, both.mute);
    try std.testing.expectEqual(both.mute + 8 + gui_style.space_xs, both.solo);
    try std.testing.expectEqual(full.name_end, both.solo + 7);
}

fn inspectorHeight(audio: bool, frame: f32, line: f32, padding: f32, gap: f32) f32 {
    const header_actions = 2 * padding + 2 * frame + gap;
    const knobs = widgets.knob_diameter + 2 * line + 3 * widgets.cell_line_gap;
    return header_actions + if (audio) gap + knobs else 0;
}

fn laneViewport(available: f32, inspector: f32, gap: f32, ruler: f32, count: usize) f32 {
    const room = if (inspector > 0) available - inspector - gap else available;
    return @max(1, @min(room, ruler + 180 * @as(f32, @floatFromInt(count))));
}

test "arrangement inspector leaves room for scrolling lanes in a short workspace" {
    const available = 458;
    const midi = inspectorHeight(false, 25, 17, 17, 8);
    const audio = inspectorHeight(true, 25, 17, 17, 8);
    try std.testing.expectEqual(92, midi);
    try std.testing.expectEqual(182, audio);
    for ([_]f32{ midi, audio }) |inspector| {
        const height = laneViewport(available, inspector, 8, 64, 104);
        try std.testing.expectEqual(available, height + 8 + inspector);
        try std.testing.expect(height >= 64 + 3 * 58);
    }
    try std.testing.expectEqual(210, laneViewport(available, 0, 8, 30, 1));
    try std.testing.expectEqual(available, laneViewport(available, 0, 8, 30, 10));
}

/// A power-of-two step keeps regular bar accents even when zoomed far out.
/// Use u64 here and in the iteration so the final increment cannot wrap.
fn barStride(count: u32, width: f32, min_w: f32) u64 {
    var stride: u64 = 1;
    const capacity: u64 = @max(1, @as(u64, @intFromFloat(width / min_w)));
    while (capacity * stride < count) stride *= 2;
    return stride;
}

fn labelFits(left: f32, width: f32, previous_end: f32, right: f32) bool {
    return left >= previous_end + gui_style.space_xs and left + width + gui_style.space_xs <= right;
}

test "arrangement ruler leaves space between changing meters and bounds long songs" {
    try std.testing.expectEqual(1, barStride(23, 796, 24));
    try std.testing.expectEqual(4, barStride(80, 796, 24));
    const max = std.math.maxInt(u32);
    try std.testing.expect(max / barStride(max, 796, 3) <= 266);
    try std.testing.expectEqual(@as(u64, 1) << 32, barStride(max, 1, 24));
    try std.testing.expect(!labelFits(256, 16, 255, 944));
    try std.testing.expect(labelFits(259, 16, 255, 944));
    try std.testing.expect(!labelFits(930, 16, 255, 944));
}

const Ruler = struct {
    draw_list: zgui.DrawList,
    left: f32,
    right: f32,
    bottom: f32,
    scale: f32,
    hovered: bool,

    fn xAt(self: Ruler, tick: u32) f32 {
        return self.left + @as(f32, @floatFromInt(tick)) * self.scale;
    }

    fn caption(self: Ruler, x: f32, y: f32, text: []const u8, ink: [4]f32) void {
        const size = zgui.calcTextSize(text, .{});
        // Leave the grid visible between labels, never through their glyphs.
        self.draw_list.addRectFilled(.{ .pmin = .{ x - 1, y }, .pmax = .{ x + size[0] + 1, y + size[1] }, .col = color(theme.bg2) });
        self.draw_list.addText(.{ x, y }, color(ink), "{s}", .{text});
    }

    fn tooltip(self: Ruler, left: f32, right: f32, y: f32, text: []const u8) void {
        const mouse = zgui.getMousePos();
        if (!self.hovered or mouse[0] < left or mouse[0] >= right or mouse[1] < y or mouse[1] >= y + zgui.getTextLineHeight()) return;
        if (!zgui.beginTooltip()) return;
        defer zgui.endTooltip();
        zgui.pushTextWrapPos(480);
        defer zgui.popTextWrapPos();
        zgui.textUnformatted(text);
    }

    fn changes(self: Ruler, proj: *const ws.Project, comptime kind: enum { tempo, meter }, y: f32) void {
        const points = if (kind == .tempo) proj.tempo_points.items else proj.meter_points.items;
        const ink = if (kind == .tempo) theme.modulation else theme.rhythm;
        var last = self.left;
        for (points, 0..) |point, i| {
            const x = self.xAt(ws.Project.tickAtBeat(point.beat));
            if (x > self.right) break;
            const top = if (x <= last + 1) y + zgui.getTextLineHeight() else y;
            self.draw_list.addLine(.{ .p1 = .{ x, top }, .p2 = .{ x, self.bottom }, .col = color(.{ ink[0], ink[1], ink[2], 0.35 }), .thickness = 1 });
            var buf: [32]u8 = undefined;
            const label = if (kind == .tempo)
                std.fmt.bufPrint(&buf, "{d:.0}{s}", .{ point.bpm, if (point.ramp_to_next) " ramp" else "" }) catch unreachable
            else
                std.fmt.bufPrint(&buf, "{d}/{d}", .{ point.numerator, point.denominator }) catch unreachable;
            const w = zgui.calcTextSize(label, .{})[0];
            const left = @min(x + gui_style.space_xs, self.right - gui_style.space_xs - w);
            if (labelFits(left, w, last, self.right)) {
                self.caption(left, y, label, ink);
                last = left + w;
            } else {
                const end = if (i + 1 < points.len) self.xAt(ws.Project.tickAtBeat(points[i + 1].beat)) else self.right;
                self.tooltip(x, @min(x + w + gui_style.space_xs, end), y, label);
            }
        }
    }

    fn sections(self: Ruler, proj: *const ws.Project, y: f32) void {
        const markers = proj.sections.items;
        for (markers, 0..) |section, i| {
            const x = self.xAt(section.tick);
            if (x >= self.right) break;
            self.draw_list.addLine(.{ .p1 = .{ x, y }, .p2 = .{ x, self.bottom }, .col = color(theme.focus), .thickness = 2 });
            const end = if (i + 1 < markers.len) @min(self.right, self.xAt(markers[i + 1].tick)) else self.right;
            var buf: [256]u8 = undefined;
            const name = tracks.fitLabel(section.name, end - x - 9, &buf);
            if (name.len > 0) self.caption(x + 5, y, name, theme.focus);
            if (name.ptr != section.name.ptr) self.tooltip(x, end, y, section.name);
        }
    }

    fn numbers(self: Ruler, proj: *const ws.Project, count: u32, y: f32) void {
        var buf: [12]u8 = undefined;
        const widest = zgui.calcTextSize(std.fmt.bufPrint(&buf, "{d}", .{count}) catch unreachable, .{})[0];
        const step = barStride(count, self.right - self.left, widest + gui_style.space_sm);
        var last = self.left;
        var bar: u64 = 0;
        while (bar < count) : (bar += step) {
            const left = self.xAt(proj.tickAtBar(@intCast(bar))) + 7;
            const label = std.fmt.bufPrint(&buf, "{d}", .{bar + 1}) catch unreachable;
            const w = zgui.calcTextSize(label, .{})[0];
            // A short bar at a meter change can be narrower than the mean.
            if (!labelFits(left, w, last, self.right)) continue;
            self.caption(left, y, label, theme.fg2);
            last = left + w;
        }
    }
};

pub fn draw(app: anytype) void {
    if (app.arrangement_clip) |selection| {
        if (!inspectorAtCursor(app, selection)) app.arrangement_clip = null;
    }
    const proj = &app.core.session.project;
    // A tempo change often lands on a meter change. Only reserve rows
    // for the maps in use, each with a full line for its own captions.
    const line_h = zgui.getTextLineHeight() + 2;
    const tempo_h = if (proj.tempo_points.items.len > 0) line_h else 0;
    const map_h = tempo_h + if (proj.meter_points.items.len > 0) line_h else 0;
    const ruler_h = 30 + map_h + if (proj.sections.items.len > 0) line_h else 0;
    const style = zgui.getStyle();
    const gap = style.item_spacing[1];
    const inspector_h = if (app.arrangement_clip) |selection|
        inspectorHeight(selectedClipIsAudio(app, selection), zgui.getFrameHeight(), zgui.getTextLineHeight(), style.window_padding[1] + style.child_border_size, gap)
    else
        0;
    // The inspector must stay reachable even when the selected lane is
    // hundreds of rows away from the end of the song.
    const viewport = laneViewport(zgui.getContentRegionAvail()[1], inspector_h, gap, ruler_h, proj.tracks.items.len);
    if (zgui.beginChild("arrangement-lanes", .{ .w = 0, .h = viewport })) {
        drawTimeline(app, ruler_h, tempo_h, map_h);
        scroll.scrollFocusIntoView();
    }
    zgui.endChild();
    if (inspector_h > 0) drawArrangementInspector(app, inspector_h);
}

fn drawTimeline(app: anytype, ruler_h: f32, tempo_h: f32, map_h: f32) void {
    const track_count = app.core.session.project.tracks.items.len;
    const ticks_per_beat = ws.time_grid.ticks_per_beat;
    const proj = &app.core.session.project;
    const content_ticks = app.core.session.arrangement.lengthTicks();
    const cursor_tick = app.core.arr_cursor_bar *| app.core.arr_grid.ticks();
    // Bar extent (and the width one bar gets) comes from the meter map, so an
    // odd-meter stretch draws its own bar length instead of the default one.
    const bar_count: u32 = @max(8, proj.barAtTick(@max(content_ticks, cursor_tick)).bar +| 2);
    const gutter_w: f32 = 132;
    const available = zgui.getContentRegionAvail();
    const lane_h = std.math.clamp((available[1] - ruler_h) / @as(f32, @floatFromInt(@max(1, track_count))), 58, 180);
    const canvas_w = @max(420, available[0]);
    const canvas_h = ruler_h + lane_h * @as(f32, @floatFromInt(track_count));
    const origin = zgui.getCursorScreenPos();
    _ = zgui.invisibleButton("arrangement-canvas", .{ .w = canvas_w, .h = canvas_h });
    const hovered = zgui.isItemHovered(.{});
    const mouse = zgui.getMousePos();
    const draw_list = zgui.getWindowDrawList();
    const timeline_x = origin[0] + gutter_w;
    const timeline_w = canvas_w - gutter_w;
    const total_ticks_u64: u64 = @max(ticks_per_beat, proj.tickAtBar(bar_count));
    const total_beats: f32 = @as(f32, @floatFromInt(total_ticks_u64)) / @as(f32, @floatFromInt(ticks_per_beat));
    const beat_w = timeline_w / total_beats;
    const px_per_tick = beat_w / @as(f32, @floatFromInt(ticks_per_beat));

    if (app.arrangement_drag) |*drag| {
        if (zgui.isMouseDown(.left)) {
            if (mouse[0] >= timeline_x) {
                const raw_tick = mouseTickAt(mouse[0], timeline_x, beat_w);
                const start_tick = raw_tick -| drag.grab_offset_tick;
                drag.target_tick = start_tick / app.core.arr_grid.ticks() * app.core.arr_grid.ticks();
            }
        } else {
            if (drag.copy) finishClipCopy(app, drag.*) else finishClipDrag(app, drag.*);
            app.arrangement_drag = null;
        }
    }

    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + canvas_w, origin[1] + canvas_h }, .col = color(theme.bg0) });
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + canvas_w, origin[1] + ruler_h }, .col = color(theme.bg2) });

    const any_soloed = for (app.core.session.project.tracks.items) |t| {
        if (t.soloed) break true;
    } else false;
    const header_x = origin[0] + gui_style.space_md;
    const digits = if (track_count >= 1000) "0000  " else if (track_count >= 100) "000  " else "00  ";
    const name_x = header_x + zgui.calcTextSize(digits, .{})[0];
    const mute_w = zgui.calcTextSize("M", .{})[0];
    const solo_w = zgui.calcTextSize("S", .{})[0];
    var stamp_hint_y: ?f32 = null;
    for (0..track_count) |ti| {
        const y = origin[1] + ruler_h + @as(f32, @floatFromInt(ti)) * lane_h;
        const selected = ti == app.core.cursor;
        scroll.noteFocusRow(selected, y, lane_h);
        draw_list.addRectFilled(.{ .pmin = .{ origin[0], y }, .pmax = .{ timeline_x, y + lane_h }, .col = color(if (selected) theme.bg4 else theme.bg2) });
        draw_list.addRectFilled(.{ .pmin = .{ timeline_x, y }, .pmax = .{ origin[0] + canvas_w, y + lane_h }, .col = color(if (selected) theme.bg3 else if (ti % 2 == 0) theme.bg1 else theme.bg0) });
        const track = app.core.session.project.tracks.items[ti];
        // Same identity mark as the tracks view: the track color as a thin
        // bar on the header's outer edge.
        if (track.color > 0) draw_list.addRectFilled(.{ .pmin = .{ origin[0], y }, .pmax = .{ origin[0] + 4, y + lane_h }, .col = color(gui_style.trackColor(track.color)) });
        const header = laneHeader(timeline_x, if (track.muted) mute_w else 0, if (track.soloed) solo_w else 0);
        var buf: [128]u8 = undefined;
        const name = tracks.fitLabel(track.name, header.name_end - name_x, &buf);
        draw_list.addText(.{ header_x, y + 11 }, color(theme.fg3), "{d:0>2}", .{ti + 1});
        draw_list.addText(.{ name_x, y + 11 }, color(if (selected) theme.fg0 else theme.fg1), "{s}", .{name});
        const rack = app.core.session.racks.items[ti];
        const rack_label: []const u8 = if (std.meta.activeTag(rack.instrument) == .empty) "empty" else rack.label;
        const detail_y = y + 11 + zgui.getTextLineHeight() + 2;
        gui_style.pushFont(.caption);
        const detail = tracks.fitLabel(rack_label, timeline_x - gui_style.space_sm - name_x, &buf);
        draw_list.addText(.{ name_x, detail_y }, color(theme.fg2), "{s}", .{detail});
        gui_style.popFont();
        if (hovered and mouse[0] < timeline_x and mouse[1] >= y and mouse[1] < y + lane_h and
            (name.ptr != track.name.ptr or detail.ptr != rack_label.ptr))
            tracks.showLabelTooltip(track.name, rack_label);
        // Mute/solo badges, same colours the tracks view gives them - a lane
        // the mix can't hear used to look exactly like one it can.
        if (track.muted) draw_list.addText(.{ header.mute, y + 11 }, color(theme.danger), "M", .{});
        if (track.soloed) draw_list.addText(.{ header.solo, y + 11 }, color(theme.rhythm), "S", .{});
        // Only the cursor's lane gets a hint. Labelling every other empty
        // lane "Empty lane" says nothing the blank row didn't already.
        const lane = app.core.session.arrangement.lane(@intCast(ti));
        if (selected and (lane == null or lane.?.clips.items.len == 0)) stamp_hint_y = y;
        draw_list.addLine(.{ .p1 = .{ origin[0], y + lane_h }, .p2 = .{ origin[0] + canvas_w, y + lane_h }, .col = color(theme.line), .thickness = 1 });
    }

    const max_grid_lines: u64 = @max(1, @as(u64, @intFromFloat(timeline_w / 4)));
    const grid_ticks: u64 = app.core.arr_grid.ticks();
    const tick_stride: u64 = @max(grid_ticks, grid_ticks * ((total_ticks_u64 / grid_ticks + max_grid_lines - 1) / max_grid_lines));
    var tick_index: u64 = 0;
    while (tick_index <= total_ticks_u64) : (tick_index += tick_stride) {
        const x = timeline_x + @as(f32, @floatFromInt(tick_index)) / @as(f32, @floatFromInt(ticks_per_beat)) * beat_w;
        const on_beat = tick_index % ticks_per_beat == 0;
        draw_list.addLine(.{
            .p1 = .{ x, origin[1] + ruler_h },
            .p2 = .{ x, origin[1] + canvas_h },
            .col = color(if (on_beat) theme.line else .{ theme.line[0], theme.line[1], theme.line[2], theme.line[3] * 0.5 }),
            .thickness = 1,
        });
    }

    // Bar lines walk the bars themselves rather than filtering the grid loop
    // above: under an odd meter a bar can start between two grid steps (7/8
    // bars are 3.5 quarter notes), and every such bar went unlined and
    // unnumbered while the ruler filtered by tick.
    const ruler = Ruler{ .draw_list = draw_list, .left = timeline_x, .right = origin[0] + canvas_w, .bottom = origin[1] + canvas_h, .scale = px_per_tick, .hovered = hovered };
    const bar_step = barStride(bar_count, timeline_w, 3);
    var bar: u64 = 0;
    while (bar <= bar_count) : (bar += bar_step) {
        const x = ruler.xAt(proj.tickAtBar(@intCast(bar)));
        if (x > ruler.right) break;
        draw_list.addLine(.{ .p1 = .{ x, origin[1] + ruler_h - 30 }, .p2 = .{ x, ruler.bottom }, .col = color(theme.bg5), .thickness = 1.5 });
    }

    // Loop region: a solid band across the top of the ruler, a wash over the
    // lanes it covers, and an edge line at each boundary. An armed-but-off
    // region (set with `(`/`)` before `L`) draws the same shape, quieter.
    if (proj.loop_end_bar > proj.loop_start_bar) {
        const alpha: f32 = if (proj.loop_enabled) 1.0 else 0.4;
        const right_edge = origin[0] + canvas_w;
        const x1 = std.math.clamp(timeline_x + @as(f32, @floatFromInt(proj.tickAtBar(proj.loop_start_bar))) * px_per_tick, timeline_x, right_edge);
        const x2 = std.math.clamp(timeline_x + @as(f32, @floatFromInt(proj.tickAtBar(proj.loop_end_bar))) * px_per_tick, timeline_x, right_edge);
        if (x2 > x1) {
            const hue = theme.rhythm;
            draw_list.addRectFilled(.{
                .pmin = .{ x1, origin[1] + ruler_h - 5 },
                .pmax = .{ x2, origin[1] + ruler_h },
                .col = color(.{ hue[0], hue[1], hue[2], 0.85 * alpha }),
            });
            draw_list.addRectFilled(.{
                .pmin = .{ x1, origin[1] + ruler_h },
                .pmax = .{ x2, origin[1] + canvas_h },
                .col = color(.{ hue[0], hue[1], hue[2], 0.08 * alpha }),
            });
            for ([2]f32{ x1, x2 }) |x| {
                if (x <= timeline_x or x >= right_edge) continue;
                draw_list.addLine(.{
                    .p1 = .{ x, origin[1] },
                    .p2 = .{ x, origin[1] + canvas_h },
                    .col = color(.{ hue[0], hue[1], hue[2], 0.7 * alpha }),
                    .thickness = 2,
                });
            }
        }
    } else if (app.core.arr_loop_start_pending) {
        const x = timeline_x + @as(f32, @floatFromInt(proj.tickAtBar(proj.loop_start_bar))) * px_per_tick;
        if (x >= timeline_x and x <= origin[0] + canvas_w) draw_list.addLine(.{
            .p1 = .{ x, origin[1] },
            .p2 = .{ x, origin[1] + canvas_h },
            .col = color(.{ theme.rhythm[0], theme.rhythm[1], theme.rhythm[2], 0.7 }),
            .thickness = 2,
        });
    }

    ruler.changes(proj, .tempo, origin[1] + 1);
    ruler.changes(proj, .meter, origin[1] + tempo_h + 1);
    ruler.sections(proj, origin[1] + map_h + 1);
    ruler.numbers(proj, bar_count, origin[1] + ruler_h - 23);

    if (stamp_hint_y) |y| {
        // Over the grid, on its own patch of lane, or the lines strike it out.
        const hint = switch (std.meta.activeTag(app.core.session.racks.items[app.core.cursor].instrument)) {
            .empty => "No instrument yet",
            .audio => "Record or :load a file here",
            else => "Press enter to stamp at cursor",
        };
        const size = zgui.calcTextSize(hint, .{});
        const at = [2]f32{ timeline_x + 12, y + @floor((lane_h - size[1]) * 0.5) };
        draw_list.addRectFilled(.{ .pmin = .{ at[0] - 6, at[1] - 3 }, .pmax = .{ at[0] + size[0] + 6, at[1] + size[1] + 3 }, .col = color(theme.bg3), .rounding = gui_style.item_rounding });
        draw_list.addText(at, color(theme.fg2), "{s}", .{hint});
    }

    if (app.core.modal.mode == .visual and app.core.cursor < track_count) {
        const anchor = (app.core.arr_visual_anchor orelse app.core.arr_cursor_bar) *| app.core.arr_grid.ticks();
        const lo = @min(anchor, cursor_tick);
        const hi = @max(anchor, cursor_tick) +| app.core.arr_grid.ticks();
        const x1 = timeline_x + @as(f32, @floatFromInt(lo)) / @as(f32, @floatFromInt(ticks_per_beat)) * beat_w;
        const x2 = timeline_x + @as(f32, @floatFromInt(hi)) / @as(f32, @floatFromInt(ticks_per_beat)) * beat_w;
        // The lane axis: `v` (blockwise) bounds it to the anchored band,
        // `V` (linewise) leaves the anchor null and the rectangle spans
        // every lane. See editors/step_grid.zig's rowRange.
        const lanes = shared_step_grid.rowRange(usize, app.core.arr_visual_lane_anchor, app.core.cursor, track_count);
        const y = origin[1] + ruler_h + @as(f32, @floatFromInt(lanes.lo)) * lane_h;
        const y2 = origin[1] + ruler_h + @as(f32, @floatFromInt(lanes.hi + 1)) * lane_h;
        draw_list.addRectFilled(.{ .pmin = .{ x1, y }, .pmax = .{ x2, y2 }, .col = color(.{ theme.rhythm[0], theme.rhythm[1], theme.rhythm[2], 0.14 }) });
        draw_list.addRect(.{ .pmin = .{ x1 + 1, y + 1 }, .pmax = .{ x2 - 1, y2 - 1 }, .col = color(.{ theme.rhythm[0], theme.rhythm[1], theme.rhythm[2], 0.6 }), .thickness = 1 });
    }

    for (app.core.session.arrangement.lanes.items, 0..) |lane, ti| {
        if (ti >= track_count) break;
        const lane_y = origin[1] + ruler_h + @as(f32, @floatFromInt(ti)) * lane_h;
        var order = PaintOrder.init(lane.clips.items);
        while (order.next()) |item| {
            const ci = item.index;
            const clip = lane.clips.items[ci];
            const x = timeline_x + @as(f32, @floatFromInt(clip.start_tick)) / @as(f32, @floatFromInt(ticks_per_beat)) * beat_w;
            const bounds = clipBounds(x, @as(f32, @floatFromInt(clip.length_ticks)) * px_per_tick);
            // Stacked layers overlap in time by design (`place` only evicts an
            // overlap on the same layer), and the higher one drew over the
            // lower one edge to edge - two clips looked like one. Step each
            // layer down so the stack shows.
            const layer_step = @min(@as(f32, @floatFromInt(clip.layer)), 3) * 7;
            const pmin = [2]f32{ bounds[0], lane_y + 5 + layer_step };
            const pmax = [2]f32{ @min(bounds[1], origin[0] + canvas_w - 1), lane_y + lane_h - 5 };
            const clip_w = pmax[0] - pmin[0];
            if (clip_w <= 0) continue;
            const selected = if (app.arrangement_clip) |selection| selection.track == ti and selection.clip == ci else false;
            // The lane's own track colour when it has one, else the content
            // accent (audio/rhythm) the clip used before track colours
            // reached this view - same fallback tui/views/arrangement.zig
            // makes with `track_color orelse acc`.
            const track_col = app.core.session.project.tracks.items[ti].color;
            const base: [4]f32 = if (track_col > 0) gui_style.trackColor(track_col) else switch (clip.content) {
                .melodic => theme.audio,
                .drum => theme.rhythm,
                .audio => theme.audio,
            };
            // A muted lane (or an unsoloed one while something else is soloed)
            // fades its clips - the badge in the gutter says which it is.
            const track = app.core.session.project.tracks.items[ti];
            const silent = track.muted or (any_soloed and !track.soloed);
            const clip_color: [4]f32 = .{ base[0], base[1], base[2], if (selected) 1 else if (silent) 0.26 else 0.68 };
            // Labels and previews sit on the darkened header strip / clip
            // body, so each ink follows what is really behind it: a mid-tone
            // track color goes dark once the strip shades it.
            const body_fill = gui_style.mixColor(theme.bg1, .{ base[0], base[1], base[2], 1 }, clip_color[3]);
            const strip_alpha: f32 = if (selected) 0.58 else 0.38;
            const ink = gui_style.legibleOn(body_fill);
            const label_ink = gui_style.legibleOn(gui_style.mixColor(body_fill, theme.bg0, strip_alpha));
            draw_list.addRectFilled(.{ .pmin = pmin, .pmax = pmax, .col = color(clip_color), .rounding = 4 });
            draw_list.addRectFilled(.{
                .pmin = pmin,
                .pmax = .{ pmax[0], @min(pmax[1], pmin[1] + 22) },
                .col = color(.{ theme.bg0[0], theme.bg0[1], theme.bg0[2], strip_alpha }),
                .rounding = 4,
            });
            if (selected) {
                widgets.focusRect(draw_list, .{ pmin[0] - 1, pmin[1] - 1 }, .{ pmax[0] + 1, pmax[1] + 1 }, 5, theme.focus);
                widgets.accentMark(draw_list, pmin, .{ @min(pmin[0] + 5, pmax[0]), pmax[1] }, theme.focus);
            }
            // A label drops its detail before its name, and stops at the
            // clip's edge or the automation mark.
            const label_pos = [2]f32{ @max(pmin[0], ruler.xAt(item.span.start)), pmin[1] };
            const label_end = @min(pmax[0], ruler.xAt(item.span.end));
            const preview = automationPreviewTarget(app, &clip);
            const label_right = label_end - @as(f32, if (preview != null) 18 else 4);
            draw_list.pushClipRect(.{ .pmin = pmin, .pmax = pmax, .intersect_with_current = true });
            switch (clip.content) {
                .melodic => |melodic| {
                    var label_buf: [32]u8 = undefined;
                    drawClipLabel(draw_list, label_pos, label_right, label_ink, std.fmt.bufPrint(&label_buf, "MIDI  {d}", .{melodic.notes.len}) catch "MIDI", "MIDI");
                    var min_pitch: u7 = 127;
                    var max_pitch: u7 = 0;
                    for (melodic.notes) |note| {
                        min_pitch = @min(min_pitch, note.pitch);
                        max_pitch = @max(max_pitch, note.pitch);
                    }
                    const pitch_span: f32 = @floatFromInt(@max(12, max_pitch -| min_pitch));
                    const preview_height = @max(8, pmax[1] - pmin[1] - 29);
                    // beat_w is px-per-beat everywhere else in this view, so laying
                    // notes out on it (instead of normalizing to the box width) keeps
                    // the preview at the timeline's real scale. That's what lets it
                    // repeat the pattern to fill a stretched clip or cut it off at a
                    // chopped one, matching rebuildSongData's actual loop/truncate.
                    if (melodic.length_beats > 0) {
                        const pattern_px = @as(f32, @floatCast(melodic.length_beats)) * beat_w;
                        var repeat_x = pmin[0];
                        var reps: u32 = 0;
                        while (repeat_x < pmax[0] and reps < 256) : (repeat_x += pattern_px) {
                            if (reps > 0) {
                                draw_list.addLine(.{ .p1 = .{ repeat_x, pmin[1] + 22 }, .p2 = .{ repeat_x, pmax[1] }, .col = color(.{ ink[0], ink[1], ink[2], 0.3 }), .thickness = 1 });
                            }
                            for (melodic.notes) |note| {
                                const note_x = repeat_x + @as(f32, @floatCast(note.start_beat)) * beat_w;
                                if (note_x >= pmax[0]) continue;
                                const note_y = pmin[1] + 26 + @as(f32, @floatFromInt(max_pitch - note.pitch)) / pitch_span * preview_height;
                                const note_w = @max(2, @as(f32, @floatCast(note.duration_beat)) * beat_w);
                                draw_list.addLine(.{ .p1 = .{ note_x, note_y }, .p2 = .{ @min(note_x + note_w, pmax[0] - 2), note_y }, .col = color(.{ ink[0], ink[1], ink[2], 0.72 }), .thickness = 2 });
                            }
                            reps += 1;
                        }
                    }
                },
                .drum => |drum| {
                    const pattern_bars = @as(f32, @floatFromInt(drum.step_count)) * @as(f32, @floatFromInt(@max(app.core.session.project.meter_denominator, 1))) / (@as(f32, @floatFromInt(@max(drum.steps_per_beat, 1))) * @as(f32, @floatFromInt(@max(app.core.session.project.beats_per_bar, 1))) * 4.0);
                    const variant = ws.dsp.DrumMachine.variantLetter(drum.variant);
                    var label_buf: [48]u8 = undefined;
                    const full = std.fmt.bufPrint(&label_buf, "PATTERN {c}  {d} bars", .{ variant, @round(pattern_bars * 100) / 100 }) catch "";
                    const name = full[0..@min(full.len, "PATTERN A".len)];
                    const name_fits = label_pos[0] + 7 + zgui.calcTextSize(name, .{})[0] <= label_right;
                    drawClipLabel(draw_list, label_pos, label_right, label_ink, full, if (name_fits) name else &.{variant});
                    // step_px is fixed by beat_w/steps_per_beat, not the clip's box
                    // width, so a chopped (shortened) clip truncates the pattern
                    // instead of squeezing every step into the smaller box, and a
                    // stretched clip repeats it - same rule fireSongStep applies
                    // with `local % len`.
                    if (drum.step_count > 0 and drum.steps_per_beat > 0) {
                        const step_px = beat_w / @as(f32, @floatFromInt(drum.steps_per_beat));
                        const pattern_px = step_px * @as(f32, @floatFromInt(drum.step_count));
                        var repeat_x = pmin[0];
                        var reps: u32 = 0;
                        while (repeat_x < pmax[0] and reps < 256) : (repeat_x += pattern_px) {
                            if (reps > 0) {
                                draw_list.addLine(.{ .p1 = .{ repeat_x, pmin[1] + 22 }, .p2 = .{ repeat_x, pmax[1] }, .col = color(.{ ink[0], ink[1], ink[2], 0.45 }), .thickness = 1 });
                            }
                            for (0..drum.step_count) |step| {
                                const grid_x = repeat_x + (@as(f32, @floatFromInt(step)) + 0.5) * step_px;
                                if (grid_x >= pmax[0]) break;
                                if (step % @max(drum.steps_per_beat, 1) == 0) {
                                    draw_list.addLine(.{
                                        .p1 = .{ grid_x, pmin[1] + 27 },
                                        .p2 = .{ grid_x, pmax[1] - 5 },
                                        .col = color(.{ ink[0], ink[1], ink[2], 0.24 }),
                                        .thickness = 1,
                                    });
                                }
                                var hits: u8 = 0;
                                for (drum.midi) |row| {
                                    if (step < row.len and row[step] != null) hits +|= 1;
                                }
                                if (hits == 0) continue;
                                const hit_h = @min(15, @as(f32, @floatFromInt(hits)) * 2);
                                draw_list.addLine(.{ .p1 = .{ grid_x, pmax[1] - 6 }, .p2 = .{ grid_x, pmax[1] - 6 - hit_h }, .col = color(.{ ink[0], ink[1], ink[2], 0.72 }), .thickness = 2 });
                            }
                            reps += 1;
                        }
                    }
                },
                .audio => |region| {
                    const source_rate: f32 = if (proj.audioSource(region.source_id)) |source| @floatFromInt(@max(source.sample_rate, 1)) else @floatFromInt(@max(proj.sample_rate, 1));
                    var label_buf: [64]u8 = undefined;
                    drawClipLabel(draw_list, label_pos, label_right, label_ink, std.fmt.bufPrint(&label_buf, "AUDIO  {d:.2} s  {d:.1} dB  T{d}/{d}", .{ @as(f32, @floatFromInt(region.source_length_frames)) / source_rate, region.gain_db, region.takeNumber(), region.takeCount() }) catch "AUDIO", "AUDIO");
                    const mid = (pmin[1] + 22 + pmax[1]) * 0.5;
                    drawClipWaveform(proj, draw_list, region, pmin[0], pmax[0], mid, (pmax[1] - pmin[1] - 22) * 0.5, ink);
                    // Fade ramps (`:clip-fade`, and the pair `:crossfade` writes)
                    // are counted in timeline frames from each clip edge, so they
                    // scale against the clip's own frame span rather than its
                    // ticks - which keeps them honest across a tempo change.
                    const clip_frames = proj.framesAtBeat(ws.time_grid.tickToBeat(clip.start_tick +| clip.length_ticks)) -|
                        proj.framesAtBeat(ws.time_grid.tickToBeat(clip.start_tick));
                    const body_top = @min(pmax[1], pmin[1] + 22);
                    if (region.fade_in_frames > 0 or region.fade_out_frames > 0) {
                        const fade_col = color(.{ ink[0], ink[1], ink[2], 0.8 });
                        const w_in = fadeWidthPx(region.fade_in_frames, clip_frames, clip_w);
                        const w_out = fadeWidthPx(region.fade_out_frames, clip_frames, clip_w);
                        if (w_in > 0) draw_list.addLine(.{ .p1 = .{ pmin[0], pmax[1] }, .p2 = .{ @min(pmin[0] + w_in, pmax[0]), body_top }, .col = fade_col, .thickness = 2 });
                        if (w_out > 0) draw_list.addLine(.{ .p1 = .{ @max(pmin[0], pmax[0] - w_out), body_top }, .p2 = .{ pmax[0], pmax[1] }, .col = fade_col, .thickness = 2 });
                    }
                },
            }
            if (preview) |target| {
                drawAutomationPreview(app, draw_list, &clip, pmin, pmax, target);
                if (label_end - label_pos[0] >= 20) draw_list.addText(.{ label_end - 16, pmin[1] + 4 }, color(theme.modulation), "A", .{});
            }
            draw_list.popClipRect();
        }
    }

    if (app.core.cursor < track_count) {
        // Always one grid cell wide, so the cursor stays readable as a
        // cursor over a clip - a box the size of the clip under it made
        // every edit ambiguous (which of the two is being addressed?).
        // The one exception is a held-enter stamp session, where the box
        // *is* the clip being sized: hold enter and h/l resize it live
        // (see editors/arrangement.zig's arr_stamp block).
        var cursor_start_tick = cursor_tick;
        var cursor_span_ticks = app.core.arr_grid.ticks();
        if (app.core.arr_stamp) {
            if (app.core.session.arrangement.lane(app.core.cursor)) |lane| {
                if (lane.clipAt(cursor_tick)) |clip| {
                    cursor_start_tick = clip.start_tick;
                    cursor_span_ticks = clip.length_ticks;
                }
            }
        }
        cursor_span_ticks = @max(cursor_span_ticks, app.core.arr_grid.ticks());
        const cursor_x = timeline_x + @as(f32, @floatFromInt(cursor_start_tick)) / @as(f32, @floatFromInt(ticks_per_beat)) * beat_w;
        const cursor_w = @max(2, @as(f32, @floatFromInt(cursor_span_ticks)) / @as(f32, @floatFromInt(ticks_per_beat)) * beat_w);
        const cursor_y = origin[1] + ruler_h + @as(f32, @floatFromInt(app.core.cursor)) * lane_h;
        // A held-enter stamp session tints the cursor so the widened box
        // reads as "adjusting this clip", not just "sitting on it".
        // Otherwise the cursor wears the lane's own track colour (the
        // generic focus tone only for an uncoloured track), matching how
        // tui/views/arrangement.zig colours its lane cells.
        const track_col = app.core.session.project.tracks.items[app.core.cursor].color;
        const cursor_col = if (app.core.arr_stamp)
            theme.rhythm
        else if (track_col > 0)
            gui_style.trackColor(track_col)
        else
            theme.focus;
        draw_list.addRectFilled(.{
            .pmin = .{ cursor_x + 1, cursor_y + 1 },
            .pmax = .{ @min(cursor_x + cursor_w, origin[0] + canvas_w - 1), cursor_y + lane_h - 1 },
            .col = color(.{ cursor_col[0], cursor_col[1], cursor_col[2], 0.16 }),
        });
        draw_list.addRect(.{
            .pmin = .{ cursor_x + 1, cursor_y + 1 },
            .pmax = .{ @min(cursor_x + cursor_w, origin[0] + canvas_w - 1), cursor_y + lane_h - 1 },
            .col = color(cursor_col),
            .thickness = 2,
        });
    }

    const snap = app.core.session.engine.uiSnapshot();
    if (snap.playing) {
        const play_beat = app.core.session.project.beatAtFrames(snap.position_frames);
        const x = timeline_x + @as(f32, @floatCast(play_beat)) * beat_w;
        if (x <= origin[0] + canvas_w) plot.timeHead(draw_list, x, origin[1], origin[1] + canvas_h);
    }

    if (hovered and zgui.isMouseClicked(.left) and mouse[0] >= timeline_x and mouse[1] < origin[1] + ruler_h) {
        const tick = mouseTickAt(mouse[0], timeline_x, beat_w);
        app.core.arr_cursor_bar = tick / app.core.arr_grid.ticks();
        app.arrangement_clip = null;
        if (zgui.isMouseDoubleClicked(.left)) app.core.handleKey(.{ .char = 's' }, app.core.now_ns);
    }

    if (track_count > 0 and hovered and zgui.isMouseClicked(.left) and mouse[1] >= origin[1] + ruler_h) {
        const ti = @min(track_count - 1, @as(usize, @intFromFloat((mouse[1] - origin[1] - ruler_h) / lane_h)));
        app.core.cursor = ti;
        app.arrangement_clip = null;
        if (mouse[0] >= timeline_x and ti < app.core.session.arrangement.lanes.items.len) {
            const tick = mouseTickAt(mouse[0], timeline_x, beat_w);
            app.core.arr_cursor_bar = tick / app.core.arr_grid.ticks();
            // The topmost clip, the one drawn on top - the first covering
            // clip in list order is the BOTTOM of a stack (see clipIndexAt).
            if (app.core.session.arrangement.lanes.items[ti].clipIndexAt(tick)) |ci| {
                const clip = app.core.session.arrangement.lanes.items[ti].clips.items[ci];
                app.arrangement_clip = .{ .track = ti, .clip = ci, .start_tick = clip.start_tick, .layer = clip.layer, .hit_tick = tick, .rack = app.core.session.racks.items[ti] };
                app.arrangement_drag = .{
                    .selection = app.arrangement_clip.?,
                    .target_tick = clip.start_tick,
                    .grab_offset_tick = tick - clip.start_tick,
                    .copy = zgui.isKeyDown(.mod_shift),
                };
            }
        }
    }
    if (track_count > 0 and hovered and zgui.isMouseClicked(.right) and mouse[1] >= origin[1] + ruler_h and mouse[0] >= timeline_x) {
        const ti = @min(track_count - 1, @as(usize, @intFromFloat((mouse[1] - origin[1] - ruler_h) / lane_h)));
        const tick = mouseTickAt(mouse[0], timeline_x, beat_w);
        app.arrangement_clip = null;
        if (ti < app.core.session.arrangement.lanes.items.len) {
            if (app.core.session.arrangement.lanes.items[ti].clipIndexAt(tick)) |ci| {
                const clip = app.core.session.arrangement.lanes.items[ti].clips.items[ci];
                app.core.cursor = ti;
                app.core.arr_cursor_bar = tick / app.core.arr_grid.ticks();
                app.arrangement_clip = .{ .track = ti, .clip = ci, .start_tick = clip.start_tick, .layer = clip.layer, .hit_tick = tick, .rack = app.core.session.racks.items[ti] };
                zgui.openPopup("clip-context", .{});
            }
        }
    }
    if (zgui.beginPopup("clip-context", .{})) {
        const selection = app.arrangement_clip;
        var action: ?u8 = null;
        var duplicate = false;
        if (zgui.menuItem("Move left", .{ .shortcut = "<" })) action = '<';
        if (zgui.menuItem("Move right", .{ .shortcut = ">" })) action = '>';
        if (zgui.menuItem("Shorten", .{ .shortcut = "-" })) action = '-';
        if (zgui.menuItem("Lengthen", .{ .shortcut = "+" })) action = '+';
        if (zgui.menuItem("Split at cursor", .{ .shortcut = "S" })) action = 'S';
        if (zgui.menuItem("Duplicate", .{})) duplicate = true;
        if (zgui.menuItem("Automation", .{ .shortcut = "a" })) action = 'a';
        if (selection) |selected| {
            if (selectedClipIsAudio(app, selected) and zgui.menuItem("Crossfade overlap", .{ .shortcut = ":crossfade" }))
                crossfadeSelection(app, selected);
        }
        if (zgui.menuItem("Cut grid cell", .{ .shortcut = "x" })) action = 'x';
        zgui.endPopup();
        if (selection) |selected| {
            if (action) |key| applyInspectorAction(app, selected, key);
            if (duplicate) duplicateClip(app, selected);
        }
    }
}

fn mouseTickAt(mouse_x: f32, timeline_x: f32, beat_w: f32) u32 {
    return ws.Project.tickAtBeat((mouse_x - timeline_x) / beat_w);
}

test "arrangement ruler mouse position maps to project ticks" {
    try std.testing.expectEqual(@as(u32, 0), mouseTickAt(80, 100, 40));
    try std.testing.expectEqual(ws.time_grid.ticks_per_beat * 2, mouseTickAt(180, 100, 40));
    // A drag can go past the last tick of a fully zoomed-out timeline.
    try std.testing.expectEqual(std.math.maxInt(u32), mouseTickAt(1000, 100, 0.000001));
}

/// Lanes are sorted by start time. Paint lower layers first so the last
/// one drawn is the one clipIndexAt selects. Within a layer the clips
/// never overlap, so the search for the next cover only moves forward.
const PaintOrder = struct {
    clips: []const ws.Clip,
    layers: std.StaticBitSet(256) = .empty,
    index: usize = 0,
    cover: usize = 0,
    covered_until: u32 = 0,

    const Span = struct {
        start: u32,
        end: u32,

        fn consider(self: *Span, left: u32, right: u32) void {
            if (right -| left > self.end - self.start) self.* = .{ .start = left, .end = right };
        }
    };

    fn init(clips: []const ws.Clip) PaintOrder {
        var order = PaintOrder{ .clips = clips };
        for (clips) |clip| order.layers.set(clip.layer);
        return order;
    }

    fn next(self: *PaintOrder) ?struct { index: usize, span: Span } {
        while (self.layers.findFirstSet()) |layer| {
            while (self.index < self.clips.len) {
                const index = self.index;
                self.index += 1;
                const clip = &self.clips[index];
                if (clip.layer != layer) continue;
                // Use the widest exposed part of the header. A long upper
                // clip can cover several consecutive clips in this layer.
                var span = Span{ .start = clip.start_tick, .end = clip.start_tick };
                while (self.cover < self.clips.len) : (self.cover += 1) {
                    const other = &self.clips[self.cover];
                    if (other.start_tick >= clip.endTick()) break;
                    if (other.layer <= layer) continue;
                    span.consider(@max(clip.start_tick, self.covered_until), other.start_tick);
                    self.covered_until = @max(self.covered_until, other.endTick());
                }
                span.consider(@max(clip.start_tick, self.covered_until), clip.endTick());
                return .{ .index = index, .span = span };
            }
            self.layers.unset(layer);
            self.index = 0;
            self.cover = 0;
            self.covered_until = 0;
        }
        return null;
    }
};

test "arrangement paints by layer and stops labels before a higher clip" {
    const allocator = std.testing.allocator;
    var clips = [_]ws.Clip{
        try ws.Clip.initMelodic(allocator, 0, 128, &.{}, 1.0),
        try ws.Clip.initMelodic(allocator, 64, 144, &.{}, 1.0),
        try ws.Clip.initMelodic(allocator, 128, 48, &.{}, 1.0),
        try ws.Clip.initMelodic(allocator, 176, 80, &.{}, 1.0),
    };
    defer for (&clips) |*clip| clip.deinit(allocator);
    clips[1].layer = 2;
    var order = PaintOrder.init(&clips);
    for ([_]usize{ 0, 2, 3, 1 }, [_]u32{ 0, 128, 208, 64 }, [_]u32{ 64, 128, 256, 208 }) |index, start, end| {
        const item = order.next().?;
        try std.testing.expectEqual(index, item.index);
        try std.testing.expectEqual(start, item.span.start);
        try std.testing.expectEqual(end, item.span.end);
    }
    try std.testing.expect(order.next() == null);
}

// Keep a narrow clip within its time span. A fixed minimum width paints
// it into the next clip even though that area selects the next one.
fn clipBounds(x: f32, span: f32) [2]f32 {
    const inset = @min(1, span / 4);
    return .{ x + inset, x + span - @min(2, span / 4) };
}

test "short clip bounds leave two adjacent one-tick clips separate" {
    const a = clipBounds(100, 2);
    const b = clipBounds(102, 3);
    try std.testing.expect(a[0] < a[1] and a[1] < b[0] and b[0] < b[1]);
    try std.testing.expect(b[1] <= 105);
    try std.testing.expectEqual([2]f32{ 101, 298 }, clipBounds(100, 200));
}

fn drawClipLabel(draw_list: anytype, pmin: [2]f32, right: f32, ink: [4]f32, full: []const u8, short: []const u8) void {
    const x = pmin[0] + 7;
    const text = if (x + zgui.calcTextSize(full, .{})[0] <= right) full else short;
    if (x + zgui.calcTextSize(text, .{})[0] > right) return;
    draw_list.addText(.{ x, pmin[1] + 4 }, color(ink), "{s}", .{text});
}

fn automationPreviewTarget(app: anytype, clip: *const ws.Clip) ?automation_ed.AutomationFocus {
    return if (automation_ed.curvePointsConst(clip, app.core.automation_focus).len > 0)
        app.core.automation_focus
    else if (clip.automation.gain.len > 0)
        .gain
    else if (clip.automation.pan.len > 0)
        .pan
    else if (clip.automation.synth_params.items.len > 0)
        .{ .synth_param = .{
            .instance_id = clip.automation.synth_params.items[0].instance_id,
            .param_id = clip.automation.synth_params.items[0].param_id,
        } }
    else
        null;
}

fn drawAutomationPreview(app: anytype, draw_list: anytype, clip: *const ws.Clip, pmin: [2]f32, pmax: [2]f32, target: automation_ed.AutomationFocus) void {
    const points = automation_ed.curvePointsConst(clip, target);
    const range = automation_ed.curveRange(&app.core, target);
    const width = pmax[0] - pmin[0];
    const top = pmin[1] + 25;
    const height = @max(4, pmax[1] - top - 4);
    const samples: usize = @max(2, @min(128, @as(usize, @intFromFloat(@max(2, width / 4)))));
    const length_beats = ws.time_grid.tickToBeat(clip.length_ticks);
    var previous: ?[2]f32 = null;
    for (0..samples + 1) |i| {
        const fraction = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(samples));
        const value = ws.dsp.automation.interpolate(points, @as(f64, fraction * @as(f32, @floatCast(length_beats)))) orelse continue;
        const normalized = std.math.clamp((value - range[0]) / (range[1] - range[0]), 0, 1);
        const point = [2]f32{ pmin[0] + fraction * width, top + (1 - normalized) * height };
        if (previous) |from| draw_list.addLine(.{ .p1 = from, .p2 = point, .col = color(theme.modulation), .thickness = 2 });
        previous = point;
    }
}

/// Shift-drag: leave the clip where it is and drop a copy at the target -
/// the same gesture the TUI's mouse path already documents, which terminals
/// tend to swallow for their own text selection. Help has pointed at the GUI
/// as the way to get it since before the GUI had it.
///
/// This is what drum programming by hand is built on: place one kick, then
/// strew it across the bar without going back to the browser for each hit.
fn finishClipCopy(app: anytype, drag: ClipDrag) void {
    if (!clipSelectionValid(&app.core.session, drag.selection)) return;
    if (drag.target_tick == drag.selection.start_tick) return;
    const allocator = app.core.allocator;
    const lane = &app.core.session.arrangement.lanes.items[drag.selection.track];
    var copy = lane.clips.items[drag.selection.clip].dupe(allocator) catch {
        app.core.setStatus("copy: out of memory", .{});
        return;
    };
    copy.start_tick = @min(drag.target_tick, std.math.maxInt(u32) - copy.length_ticks);
    // Snapshot before placing: the copy may evict a clip it lands on, and
    // undo has to bring that one back too.
    var before = history.captureLane(&app.core, @intCast(drag.selection.track));
    lane.place(allocator, copy) catch {
        // place owns the copy even on failure. Only the snapshot is ours.
        if (before) |*entry| entry.deinit(allocator);
        app.core.setStatus("copy: out of memory", .{});
        return;
    };
    history.push(&app.core, before);
    if (app.core.session.song_mode) app.core.session.rebuildSongData();
    followClip(app, drag.selection, copy.start_tick);
}

test "a failed clip copy leaves the original and undo stack intact" {
    const allocator = std.testing.allocator;
    var app: @import("../app.zig").App = .{ .core = try @import("../../ui/app.zig").App.init(allocator, std.testing.io) };
    defer app.deinit();
    const lane = &app.core.session.arrangement.lanes.items[0];
    try lane.clips.ensureTotalCapacityPrecise(allocator, 1);
    try lane.place(allocator, try ws.Clip.initMelodic(allocator, 0, 32, &.{.{ .pitch = 60, .start_beat = 0, .duration_beat = 0.25 }}, 1));
    const selection: ClipSelection = .{ .track = 0, .clip = 0, .start_tick = 0, .rack = app.core.session.racks.items[0] };
    // Let the notes and the two snapshot allocations succeed, then fail
    // the growth of the full lane, including any in-place resize.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 3, .resize_fail_index = 0 });
    app.core.allocator = failing.allocator();
    defer app.core.allocator = allocator;
    duplicateClip(&app, selection);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(1, lane.clips.items.len);
    try std.testing.expectEqual(60, lane.clips.items[0].content.melodic.notes[0].pitch);
    try std.testing.expectEqual(0, app.core.history.undo_stack.items.len);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

// Moving or copying a clip can change its slot. A different layer can
// begin at exactly the same tick, so both coordinates have to match.
fn followClip(app: anytype, selection: ClipSelection, start: u32) void {
    const lane = &app.core.session.arrangement.lanes.items[selection.track];
    app.core.cursor = selection.track;
    app.core.arr_cursor_bar = start / app.core.arr_grid.ticks();
    app.arrangement_clip = null;
    for (lane.clips.items, 0..) |clip, index| {
        if (clip.start_tick != start or clip.layer != selection.layer) continue;
        app.arrangement_clip = .{ .track = selection.track, .clip = index, .start_tick = start, .layer = selection.layer, .rack = selection.rack };
        return;
    }
}

fn finishClipDrag(app: anytype, drag: ClipDrag) void {
    if (!clipSelectionValid(&app.core.session, drag.selection)) return;
    const grid = app.core.arr_grid.ticks();
    const from = drag.selection.start_tick / grid;
    const to = drag.target_tick / grid;
    if (from == to) return;
    editSelectedClip(app, drag.selection, .move, @as(i64, to) - from);
}

// A grid cell can start in a different clip, or on another layer. Keep
// the grid's step size, but apply it to the slot the mouse selected.
fn editSelectedClip(app: anytype, selection: ClipSelection, edit: enum { move, resize }, delta: i64) void {
    const lane = &app.core.session.arrangement.lanes.items[selection.track];
    const clip = &lane.clips.items[selection.clip];
    const value = if (edit == .move) &clip.start_tick else &clip.length_ticks;
    const limit = std.math.maxInt(u32) - (if (edit == .move) clip.length_ticks else clip.start_tick);
    const tick = @as(i64, value.*) + delta * app.core.arr_grid.ticks();
    const next: u32 = @intCast(std.math.clamp(tick, @intFromBool(edit == .resize), limit));
    if (next == value.*) return;
    history.recordLane(&app.core, @intCast(selection.track));
    value.* = next;
    const start = clip.start_tick;
    lane.reseat(app.core.allocator, selection.clip) catch {
        app.arrangement_clip = null;
        app.core.setStatus("clip edit failed (out of memory)", .{});
        return;
    };
    const steps = std.math.lossyCast(i32, delta);
    if (edit == .move) {
        app.core.last_edit = .{ .arr_move_clip = .{ .delta = steps } };
        app.core.setStatus("clip → bar {d}", .{app.core.session.project.barAtTick(start).bar + 1});
    } else {
        app.core.last_edit = .{ .arr_resize_clip = .{ .delta = steps } };
        app.core.setStatus("clip length {d:.2} beats", .{ws.time_grid.tickToBeat(next)});
    }
    followClip(app, selection, start);
    if (app.core.session.song_mode) app.core.session.rebuildSongData();
}

test "clip selection rejects a replacement track at the same coordinates" {
    var session = try ws.Session.initDefault(std.testing.allocator);
    defer session.deinit();
    try session.arrangement.lanes.items[0].place(std.testing.allocator, try ws.Clip.initMelodic(std.testing.allocator, 16, 16, &.{}, 1.0));
    const selection: ClipSelection = .{ .track = 0, .clip = 0, .start_tick = 16, .rack = session.racks.items[0] };
    try std.testing.expect(clipSelectionValid(&session, selection));
    try std.testing.expect(session.arrangement.lanes.items[0].removeAt(std.testing.allocator, 16));
    try std.testing.expect(!clipSelectionValid(&session, selection));
    try session.arrangement.lanes.items[0].place(std.testing.allocator, try ws.Clip.initMelodic(std.testing.allocator, 32, 16, &.{}, 1.0));
    try std.testing.expect(!clipSelectionValid(&session, selection));
    try std.testing.expect(session.arrangement.lanes.items[0].removeAt(std.testing.allocator, 32));
    try session.arrangement.lanes.items[0].place(std.testing.allocator, try ws.Clip.initMelodic(std.testing.allocator, 16, 16, &.{}, 1.0));

    _ = try session.addTrack("replacement");
    try session.arrangement.lanes.items[1].place(std.testing.allocator, try ws.Clip.initMelodic(std.testing.allocator, 16, 16, &.{}, 1.0));
    try session.deleteTrack(0);

    try std.testing.expect(!clipSelectionValid(&session, selection));
}

fn drawArrangementInspector(app: anytype, child_h: f32) void {
    const selection = app.arrangement_clip orelse return;
    var action: ?u8 = null;
    var crossfade = false;
    var duplicate = false;
    if (widgets.beginCard("arrangement-inspector", 0, child_h)) {
        const clip = app.core.session.arrangement.lanes.items[selection.track].clips.items[selection.clip];
        widgets.sectionTitle("CLIP", theme.focus);
        zgui.sameLine(.{ .spacing = gui_style.space_md });
        zgui.text("Track {d:0>2}", .{selection.track + 1});
        zgui.sameLine(.{ .spacing = gui_style.space_md });
        zgui.textColored(theme.fg2, "start  {d:.2} beats", .{ws.time_grid.tickToBeat(clip.start_tick)});
        zgui.sameLine(.{ .spacing = gui_style.space_md });
        zgui.textColored(theme.fg2, "length  {d:.2} beats", .{ws.time_grid.tickToBeat(clip.length_ticks)});
        zgui.sameLine(.{ .spacing = gui_style.space_md });
        zgui.textColored(theme.fg2, "{s}", .{switch (clip.content) {
            .melodic => "MIDI",
            .drum => "DRUM PATTERN",
            .audio => "AUDIO REGION",
        }});
        if (widgets.iconButton(icons.left ++ "##clip-move-left", "Move left  <")) action = '<';
        zgui.sameLine(.{ .spacing = 6 });
        if (widgets.iconButton(icons.right ++ "##clip-move-right", "Move right  >")) action = '>';
        zgui.sameLine(.{ .spacing = 6 });
        if (widgets.iconButton(icons.minus ++ "##clip-shorter", "Shorten clip  -")) action = '-';
        zgui.sameLine(.{ .spacing = 6 });
        if (widgets.iconButton(icons.plus ++ "##clip-longer", "Lengthen clip  +")) action = '+';
        zgui.sameLine(.{ .spacing = 6 });
        if (widgets.iconButton(icons.slicer ++ "##clip-split", "Split at cursor  S")) action = 'S';
        zgui.sameLine(.{ .spacing = 6 });
        if (widgets.iconButton(icons.redo ++ "##clip-duplicate", "Duplicate after clip")) duplicate = true;
        zgui.sameLine(.{ .spacing = 6 });
        if (widgets.iconButton(icons.automation ++ "##clip-automation", "Edit automation  a")) action = 'a';
        if (clip.content == .audio) {
            zgui.sameLine(.{ .spacing = 6 });
            if (widgets.iconButton(icons.phase ++ "##clip-crossfade", "Crossfade overlapping layer  :crossfade")) crossfade = true;
        }
        zgui.sameLine(.{ .spacing = 6 });
        zgui.pushStyleColor4f(.{ .idx = .button_hovered, .c = gui_style.mixColor(theme.bg1, theme.danger, 0.22) });
        if (widgets.iconButton(icons.close ++ "##clip-delete", "Cut grid cell on all layers  x")) action = 'x';
        zgui.popStyleColor(.{});
        if (clip.content == .audio) drawAudioRegionControls(app, selection, clip.length_ticks);
    }
    widgets.endCard();
    if (action) |key| applyInspectorAction(app, selection, key);
    if (duplicate) duplicateClip(app, selection);
    if (crossfade) crossfadeSelection(app, selection);
}

fn duplicateClip(app: anytype, selection: ClipSelection) void {
    if (!clipSelectionValid(&app.core.session, selection)) return;
    const clip = app.core.session.arrangement.lanes.items[selection.track].clips.items[selection.clip];
    finishClipCopy(app, .{
        .selection = selection,
        .target_tick = clip.endTick(),
        .grab_offset_tick = 0,
        .copy = true,
    });
}

/// Gain, fades, stretch and reverse for the selected audio region - the
/// same values `:clip-gain`, `:clip-fade`, `:clip-stretch` and
/// `:clip-reverse` set, on the dials that make them findable without
/// knowing the command exists.
fn drawAudioRegionControls(app: anytype, selection: ClipSelection, length_ticks: u32) void {
    // Knobs write their value before returning. Keep the live lane intact
    // until we know whether the gesture needs an undo snapshot.
    var region = app.core.session.arrangement.lanes.items[selection.track].clips.items[selection.clip].content.audio;
    const proj = &app.core.session.project;
    const sr: f32 = @floatFromInt(@max(proj.sample_rate, 1));
    // A fade cannot outrun the clip it shapes; the engine clamps it to the
    // region span anyway (see `Session.syncAudioRegions`), so the dial stops
    // where the audible effect does.
    const clip_seconds: f32 = @max(0.01, @as(f32, @floatCast(proj.secondsAtBeat(
        ws.time_grid.tickToBeat(length_ticks),
    ))));

    var fade_in = @as(f32, @floatFromInt(region.fade_in_frames)) / sr;
    var fade_out = @as(f32, @floatFromInt(region.fade_out_frames)) / sr;
    var buf: [32]u8 = undefined;

    const gain = widgets.knobCell("gain", "##clip-gain", std.fmt.bufPrint(&buf, "{d:.1} dB", .{region.gain_db}) catch "", .{
        .v = &region.gain_db,
        .min = -60,
        .max = 24,
        .accent = theme.audio,
    });
    if (gain.reset) region.gain_db = 0;

    zgui.sameLine(.{ .spacing = 6 });
    var in_buf: [32]u8 = undefined;
    const fin = widgets.knobCell("fade in", "##clip-fade-in", std.fmt.bufPrint(&in_buf, "{d:.2} s", .{fade_in}) catch "", .{
        .v = &fade_in,
        .min = 0,
        .max = clip_seconds,
        .accent = theme.audio,
        .skew = 2,
    });
    if (fin.changed) region.fade_in_frames = @intFromFloat(@max(0, fade_in) * sr);
    if (fin.reset) region.fade_in_frames = 0;

    zgui.sameLine(.{ .spacing = 6 });
    var out_buf: [32]u8 = undefined;
    const fout = widgets.knobCell("fade out", "##clip-fade-out", std.fmt.bufPrint(&out_buf, "{d:.2} s", .{fade_out}) catch "", .{
        .v = &fade_out,
        .min = 0,
        .max = clip_seconds,
        .accent = theme.audio,
        .skew = 2,
    });
    if (fout.changed) region.fade_out_frames = @intFromFloat(@max(0, fade_out) * sr);
    if (fout.reset) region.fade_out_frames = 0;

    zgui.sameLine(.{ .spacing = 6 });
    var stretch_buf: [32]u8 = undefined;
    const stretch = widgets.knobCell("stretch", "##clip-stretch", std.fmt.bufPrint(&stretch_buf, "{d:.3}x", .{region.stretch_ratio}) catch "", .{
        .v = &region.stretch_ratio,
        .min = 0.125,
        .max = 8,
        .accent = theme.audio,
        .logarithmic = true,
    });
    if (stretch.reset) region.stretch_ratio = 1;

    const switch_w = 2 * widgets.knobCellW();
    zgui.sameLine(.{ .spacing = 6 });
    if (widgets.segmentedCell("direction", "##clip-reverse", &.{ "Forward", "Reverse" }, @intFromBool(region.reverse), theme.audio, false, switch_w)) |index|
        region.reverse = index == 1;
    zgui.sameLine(.{ .spacing = 6 });
    if (widgets.segmentedCell("fade curve", "##clip-fade-curve", &.{ "Linear", "Equal power" }, @intFromBool(region.fade_curve == .equal_power), theme.audio, false, switch_w)) |index|
        region.fade_curve = if (index == 1) .equal_power else .linear;

    applyAudioEdit(app, region, zgui.isMouseDown(.left) and !zgui.isMouseClicked(.left));
}

fn applyAudioEdit(app: anytype, next: ws.Clip.AudioRegion, dragging: bool) void {
    const selection = &app.arrangement_clip.?;
    const region = &app.core.session.arrangement.lanes.items[selection.track].clips.items[selection.clip].content.audio;
    if (!dragging) selection.knob_drag = false;
    if (std.meta.eql(region.*, next)) return;
    // A drag is a single edit. Wheel and reset gestures don't activate
    // the dial, so record them on the first actual change too.
    if (!selection.knob_drag) history.recordLane(&app.core, @intCast(selection.track));
    selection.knob_drag = dragging;
    region.* = next;
    if (app.core.session.song_mode) app.core.session.rebuildSongData();
    app.core.dirty = true;
}

test "audio inspector wheel and reset undo separately and a knob drag undoes once" {
    const allocator = std.testing.allocator;
    var app: @import("../app.zig").App = .{ .core = try @import("../../ui/app.zig").App.init(allocator, std.testing.io) };
    defer app.deinit();
    app.core.view = .arrangement;
    const lane = &app.core.session.arrangement.lanes.items[0];
    var audio: ws.Clip.AudioRegion = .{ .source_id = 1, .source_start_frame = 0, .source_length_frames = 48000, .gain_db = -60 };
    try lane.place(allocator, ws.Clip.initAudio(0, 256, audio));
    app.arrangement_clip = .{ .track = 0, .clip = 0, .start_tick = 0, .rack = app.core.session.racks.items[0] };
    applyAudioEdit(&app, audio, true);
    try std.testing.expectEqual(0, app.core.history.undo_stack.items.len);
    audio.gain_db = 0;
    applyAudioEdit(&app, audio, false);
    audio.gain_db = 0.42;
    applyAudioEdit(&app, audio, false);
    audio.fade_in_frames = 20;
    applyAudioEdit(&app, audio, true);
    audio.fade_in_frames = 80;
    applyAudioEdit(&app, audio, true);
    applyAudioEdit(&app, audio, false);
    try std.testing.expectEqual(3, app.core.history.undo_stack.items.len);
    history.doUndo(&app.core);
    try std.testing.expectEqual(0, lane.clips.items[0].content.audio.fade_in_frames);
    try std.testing.expectEqual(@as(f32, 0.42), lane.clips.items[0].content.audio.gain_db);
    history.doUndo(&app.core);
    try std.testing.expectEqual(0, lane.clips.items[0].content.audio.gain_db);
    history.doUndo(&app.core);
    try std.testing.expectEqual(-60, lane.clips.items[0].content.audio.gain_db);
    history.doRedo(&app.core);
    try std.testing.expectEqual(0, lane.clips.items[0].content.audio.gain_db);
}

fn inspectorAtCursor(app: anytype, selection: ClipSelection) bool {
    if (selection.track != app.core.cursor or !clipSelectionValid(&app.core.session, selection)) return false;
    const clip = &app.core.session.arrangement.lanes.items[selection.track].clips.items[selection.clip];
    const grid = app.core.arr_grid.ticks();
    const cursor = app.core.arr_cursor_bar *| grid;
    return clip.start_tick < cursor +| grid and cursor < clip.endTick();
}

// An off-grid click can address a different clip than the keyboard
// cursor. Resolve the actual hit for commands that look up a clip by tick.
fn selectedTick(app: anytype, selection: ClipSelection) ?u32 {
    const lane = &app.core.session.arrangement.lanes.items[selection.track];
    const cursor = app.core.arr_cursor_bar *| app.core.arr_grid.ticks();
    if (lane.clipIndexAt(cursor) == selection.clip) return cursor;
    if (selection.hit_tick) |hit| {
        if (lane.clipIndexAt(hit) == selection.clip) return hit;
    }
    // A move or a copy can put the start under another clip. Walk the
    // higher clips in start order to find the first exposed tick.
    const end = lane.clips.items[selection.clip].endTick();
    var tick = selection.start_tick;
    for (lane.clips.items) |other| {
        if (other.start_tick > tick) break;
        if (other.layer <= selection.layer) continue;
        tick = @max(tick, other.endTick());
        if (tick >= end) return null;
    }
    return tick;
}

fn crossfadeSelection(app: anytype, selection: ClipSelection) void {
    if (!inspectorAtCursor(app, selection)) return;
    const tick = selectedTick(app, selection) orelse return;
    const grid = app.core.arr_grid;
    const cursor = app.core.arr_cursor_bar;
    defer {
        app.core.arr_grid = grid;
        app.core.arr_cursor_bar = cursor;
    }
    app.core.arr_grid = .one_twenty_eighth;
    app.core.arr_cursor_bar = tick;
    commands.run(&app.core, "crossfade");
}

fn applyInspectorAction(app: anytype, selection: ClipSelection, key: u8) void {
    if (!inspectorAtCursor(app, selection)) return;
    const lane = &app.core.session.arrangement.lanes.items[selection.track];
    const snapped = app.core.arr_cursor_bar *| app.core.arr_grid.ticks();
    if (lane.clipIndexAt(snapped) != selection.clip) switch (key) {
        '<', '>', '+', '-' => {
            const count = app.core.takeCount();
            const steps = if (key == '<' or key == '-') -count else count;
            editSelectedClip(app, selection, if (key == '<' or key == '>') .move else .resize, steps);
            return;
        },
        'a' => {
            automation_ed.switchTo(&app.core, @intCast(selection.track), selectedTick(app, selection) orelse return);
            return;
        },
        else => {},
    };
    app.core.handleKey(.{ .char = key }, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds);
    if (key == 'x') {
        app.arrangement_clip = null;
        return;
    }
    if (app.core.view != .arrangement or selection.track >= app.core.session.arrangement.lanes.items.len) return;
    const cursor_tick = app.core.arr_cursor_bar *| app.core.arr_grid.ticks();
    if (lane.clipIndexAt(cursor_tick)) |index| {
        app.arrangement_clip = .{ .track = selection.track, .clip = index, .start_tick = lane.clips.items[index].start_tick, .layer = lane.clips.items[index].layer, .rack = selection.rack };
        return;
    }
    app.arrangement_clip = null;
}

test "arrangement drag moves the grabbed layer even when another covers its start" {
    const allocator = std.testing.allocator;
    var app: @import("../app.zig").App = .{ .core = try @import("../../ui/app.zig").App.init(allocator, std.testing.io) };
    defer app.deinit();
    app.core.view = .arrangement;
    const lane = &app.core.session.arrangement.lanes.items[0];
    var upper = try ws.Clip.initMelodic(allocator, 0, 256, &.{}, 1.0);
    upper.layer = 1;
    try lane.place(allocator, upper);
    try lane.place(allocator, try ws.Clip.initMelodic(allocator, 128, 384, &.{}, 1.0));
    const selection: ClipSelection = .{ .track = 0, .clip = 1, .start_tick = 128, .rack = app.core.session.racks.items[0] };
    app.arrangement_clip = selection;
    finishClipDrag(&app, .{ .selection = selection, .target_tick = 192, .grab_offset_tick = 224 });
    try std.testing.expect(lane.clipStartingAt(0, 1) != null);
    try std.testing.expect(lane.clipStartingAt(192, 0) != null);
    try std.testing.expectEqual(192, app.arrangement_clip.?.start_tick);
    history.doUndo(&app.core);
    try std.testing.expect(lane.clipStartingAt(128, 0) != null);
    history.doRedo(&app.core);
    try std.testing.expect(lane.clipStartingAt(192, 0) != null);
    try std.testing.expectEqual(256, selectedTick(&app, app.arrangement_clip.?).?);
    applyInspectorAction(&app, app.arrangement_clip.?, 'a');
    try std.testing.expectEqual(192, app.core.automation_clip.?.start_tick);
    try std.testing.expectEqual(0, app.core.automation_clip.?.layer);
    // A second cover starting where the first ends hides the rest.
    var cover = try ws.Clip.initMelodic(allocator, 256, 320, &.{}, 1.0);
    cover.layer = 1;
    try lane.place(allocator, cover);
    try std.testing.expect(selectedTick(&app, app.arrangement_clip.?) == null);
}

test "arrangement inspector edits the short clip clicked inside a grid cell" {
    const allocator = std.testing.allocator;
    var app: @import("../app.zig").App = .{ .core = try @import("../../ui/app.zig").App.init(allocator, std.testing.io) };
    defer app.deinit();
    app.core.view = .arrangement;
    const lane = &app.core.session.arrangement.lanes.items[0];
    try lane.place(allocator, try ws.Clip.initMelodic(allocator, 0, 36, &.{}, 1.0));
    try lane.place(allocator, try ws.Clip.initMelodic(allocator, 36, 12, &.{}, 1.0));
    const selection: ClipSelection = .{ .track = 0, .clip = 1, .start_tick = 36, .rack = app.core.session.racks.items[0] };
    app.arrangement_clip = selection;
    app.core.arr_cursor_bar = 1;
    applyInspectorAction(&app, selection, '+');
    try std.testing.expectEqual(2, lane.clips.items.len);
    try std.testing.expectEqual(36, lane.clips.items[0].length_ticks);
    try std.testing.expectEqual(44, lane.clips.items[1].length_ticks);
    try std.testing.expectEqual(1, app.arrangement_clip.?.clip);
    history.doUndo(&app.core);
    try std.testing.expectEqual(12, lane.clips.items[1].length_ticks);
    app.core.arr_cursor_bar = 2;
    try std.testing.expect(!inspectorAtCursor(&app, selection));
    app.core.arr_cursor_bar = 1;
    app.core.cursor = 1;
    try std.testing.expect(!inspectorAtCursor(&app, selection));
    app.core.cursor = 0;
    applyInspectorAction(&app, selection, 'a');
    try std.testing.expectEqual(36, app.core.automation_clip.?.start_tick);
    try std.testing.expectEqual(ws.time_grid.Division.quarter, app.core.arr_grid);
}
