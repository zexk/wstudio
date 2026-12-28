//! Track overview: one chrome row per track/group plus the pinned master row.

const std = @import("std");
const ws = @import("wstudio");
const format = @import("../../ui/format.zig");
const spectrum_ed = @import("../../ui/editors/fx_editor.zig");
const icons = @import("../../ui/icons.zig");
const gui_style = @import("../style.zig");
const scroll = @import("../scroll.zig");
const meters = @import("../meters.zig");
const widgets = @import("../widgets.zig");
const zgui = @import("zgui");

const color = gui_style.color;
const trackColor = gui_style.trackColor;
const legibleOn = gui_style.legibleOn;
const theme = &gui_style.palette;

/// Left number/glyph strip and right info block are fixed-width so they
/// never drift with the panel's width - only the middle (name, FX chips)
/// stretches. This is also what keeps the info block *pinned* to the true
/// right edge instead of the old `width - <magic offset>` scheme, which
/// left a growing dead gap on wide windows.
const block_w: f32 = 252;
const block_margin: f32 = 8;

fn blockX0(origin_x: f32, width: f32) f32 {
    return origin_x + width - block_margin - block_w;
}

/// The row's own right edge: `block_margin` in from the content region, the
/// same edge the info block, cursor underlay and cursor outline all end on.
/// Everything row-wide has to use this - a full-`width` background behind
/// them just leaves a strip of bare row tone past the accent block that the
/// cursor never covers.
fn rowRight(origin_x: f32, width: f32) f32 {
    return origin_x + width - block_margin;
}

/// Horizontal padding inside the info block - the gain readout, the trim
/// meter and the badge cluster all breathe from this same inset, so the
/// block's contents sit symmetrically instead of crowding its right corner.
const block_inset: f32 = 16;

/// Mute/solo/arm chips: fixed size, laid out right-to-left from the info
/// block's inner right edge, so slot 0 is the rightmost.
const badge_w: f32 = 20;
const badge_h: f32 = 20;
const badge_pitch: f32 = badge_w + gui_style.space_xs;

fn badgeX(block_x0: f32, slot: f32) f32 {
    return block_x0 + block_w - block_inset - badge_w - slot * badge_pitch;
}

/// Vertical layout of an info block's two stacked lines (controls on top,
/// meter below). The stack is centered on the row, and the gap between the
/// lines opens up to `stack_breath` when the row is tall enough - so the
/// controls ride high and the meter low instead of both hugging the middle.
const stack_breath: f32 = 20;
const meter_bar_h: f32 = 4;
const meter_gap: f32 = 2;

fn stackTops(center_y: f32, height: f32, controls_h: f32, meter_h: f32) struct { controls: f32, meter: f32 } {
    const stack_h = @min(height - 12, controls_h + meter_h + stack_breath);
    const top = center_y - stack_h / 2;
    return .{ .controls = top, .meter = top + stack_h - meter_h };
}

test "info-block stack is centered with its lines pushed apart" {
    const s = stackTops(100, 112, 22, 10);
    try std.testing.expectEqual(@as(f32, 74), s.controls);
    // Equal breathing room above the controls and below the meter.
    try std.testing.expectEqual(100 - s.controls, s.meter + 10 - 100);
    // A short row falls back to whatever gap still fits, still centered.
    const tight = stackTops(100, 52, 22, 10);
    try std.testing.expectEqual(@as(f32, 80), tight.controls);
    try std.testing.expectEqual(@as(f32, 110), tight.meter);
}

/// The mixer row's top line inside the info block: gain, pan, then the
/// badge cluster, each group separated by `group_gap` and the outer two
/// flush against `block_inset` on their own side. Sized so the three add up
/// to the block's inner width with exactly two gaps left over - the whole
/// point is that nothing bunches in the middle with dead space at the edges.
const group_gap: f32 = gui_style.space_sm;
const badge_cluster_w: f32 = badge_pitch * 2 + badge_w;
const gain_w: f32 = 76;
const pan_w: f32 = block_w - 2 * block_inset - 2 * group_gap - gain_w - badge_cluster_w;

test "info-block groups fill the inner width without bunching" {
    try std.testing.expectEqual(block_w - 2 * block_inset, gain_w + group_gap + pan_w + group_gap + badge_cluster_w);
    // The badge cluster ends exactly on the right inset, mirroring gain's
    // left one - `badgeX` counts back from the block's right edge.
    try std.testing.expectEqual(block_inset + gain_w + group_gap + pan_w + group_gap, badgeX(0, 2));
}

/// Mixer-console pan readout: `C`, or the side plus how far it leans (L100
/// … C … R100). Null-terminated because it is handed to ImGui as a drag's
/// value format - and deliberately without the `%` `ui/format.zig`'s own
/// `panLabel` carries, since a stray `%` in a printf format string is what
/// ImGui would try to expand.
fn panFmt(buf: []u8, pan: f32) [:0]const u8 {
    if (@abs(pan) < format.pan_center_epsilon) return "C";
    return std.fmt.bufPrintZ(buf, "{s}{d:.0}", .{ format.panLetter(pan), @abs(pan) * 100 }) catch "C";
}

test "pan drag reads as a mixer console, not a signed percentage" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("C", panFmt(&buf, 0));
    try std.testing.expectEqualStrings("C", panFmt(&buf, -0.001));
    try std.testing.expectEqualStrings("L100", panFmt(&buf, -1.0));
    try std.testing.expectEqualStrings("R42", panFmt(&buf, 0.42));
}

const MixerDrag = struct {
    id: [:0]const u8,
    x: f32,
    y: f32,
    w: f32,
    value: f32,
    min: f32,
    max: f32,
    /// Units per pixel of horizontal drag.
    speed: f32,
    /// What a right-click or double-click snaps back to.
    default: f32,
    centered_fill: bool = false,
    cfmt: [:0]const u8,
};

const MixerDragResult = struct {
    value: f32,
    changed: bool,
    activated: bool,
    /// The edit is over and worth an undo entry - a released drag, or the
    /// click that reset the control.
    finished: bool,
};

fn displayZero(value: f32) f32 {
    return if (@abs(value) < 0.05) 0 else value;
}

test "mixer values displayed to one decimal never show negative zero" {
    try std.testing.expectEqual(@as(f32, 0), displayZero(-0.049));
    try std.testing.expectEqual(@as(f32, -0.1), displayZero(-0.1));
}

/// One mixer control inside a row's info block. A drag rather than a
/// slider: dragging is what a mixer strip does, and it comes with ImGui's
/// own shift (coarse, 10x) and alt (fine, 1/100) modifiers, which a
/// position-mapped slider cannot have. Right-click or double-click snaps
/// back to `default` - ImGui's own type-a-value box is off (`no_input`)
/// precisely so right-click is free for the reset, which is the gesture
/// people actually reach for on a fader.
fn mixerDrag(args: MixerDrag) MixerDragResult {
    var value = displayZero(args.value);
    zgui.setCursorScreenPos(.{ args.x, args.y });
    zgui.setNextItemWidth(args.w);
    var changed = zgui.dragFloat(args.id, .{
        .v = &value,
        .speed = args.speed,
        .min = args.min,
        .max = args.max,
        .cfmt = args.cfmt,
        .flags = .{ .always_clamp = true, .no_input = true },
    });
    const hovered = zgui.isItemHovered(.{});
    const wheel = hovered and gui_style.wheel_delta != 0;
    if (wheel) {
        gui_style.wheel_consumed = true;
        const scale: f32 = if (zgui.isKeyDown(.mod_shift)) 10 else if (zgui.isKeyDown(.mod_alt)) 0.01 else 1;
        value = std.math.clamp(value + gui_style.wheel_delta * args.speed * scale, args.min, args.max);
        changed = true;
    }
    const reset = hovered and
        (zgui.isMouseClicked(.right) or zgui.isMouseDoubleClicked(.left));
    if (reset) {
        value = args.default;
        changed = true;
    }
    value = displayZero(value);
    const t = std.math.clamp((value - args.min) / (args.max - args.min), 0, 1);
    const anchor: f32 = if (args.centered_fill) std.math.clamp((args.default - args.min) / (args.max - args.min), 0, 1) else 0;
    const item_min = zgui.getItemRectMin();
    const item_max = zgui.getItemRectMax();
    zgui.getWindowDrawList().addRectFilled(.{
        .pmin = .{ item_min[0] + args.w * @min(anchor, t), item_max[1] - 3 },
        .pmax = .{ item_min[0] + args.w * @max(anchor, t), item_max[1] },
        .col = color(theme.fg3),
        .rounding = gui_style.item_rounding,
    });
    return .{
        .value = value,
        .changed = changed,
        // A right-click reset never activates the drag itself, so it has to
        // open the undo entry it also closes, or the reset isn't undoable.
        .activated = wheel or reset or zgui.isItemActivated(),
        .finished = wheel or reset or zgui.isItemDeactivatedAfterEdit(),
    };
}

/// Rows shrink toward `row_min_h` as tracks are added, but never grow past
/// what their two text lines and the mixer stack need: a few tracks on a
/// tall window otherwise stretch into mostly empty bands.
const row_min_h: f32 = 52;
const row_max_h: f32 = 64;

/// Name line and caption-sized detail line as one block centered on the row.
fn labelTops(origin_y: f32, height: f32) struct { name: f32, detail: f32 } {
    const line = zgui.getTextLineHeight();
    const top = origin_y + (height - 2 - (line + 2 + line * 0.8)) / 2;
    return .{ .name = top, .detail = top + line + 2 };
}

fn textWidth(text: []const u8) f32 {
    return zgui.calcTextSize(text, .{})[0];
}

/// Fit names in the current font, keeping whole UTF-8 characters.
pub fn fitLabel(text: []const u8, width: f32, buf: []u8) []const u8 {
    return fitMeasured(text, width, buf, textWidth);
}

fn fitMeasured(text: []const u8, width: f32, buf: []u8, comptime measure: fn ([]const u8) f32) []const u8 {
    if (text.len <= buf.len and measure(text) <= width) return text;
    const ellipsis = "…";
    const room = width - measure(ellipsis);
    if (room < 0 or buf.len < ellipsis.len) return "";
    var len: usize = 0;
    var limit: usize = @min(text.len, buf.len - ellipsis.len);
    while (len < limit) {
        const mid = (len + limit + 1) / 2;
        var end = mid;
        while (end < text.len and text[end] & 0xc0 == 0x80) end += 1;
        if (end <= limit and measure(text[0..end]) <= room) len = end else limit = mid - 1;
    }
    @memcpy(buf[0..len], text[0..len]);
    @memcpy(buf[len..][0..ellipsis.len], ellipsis);
    return buf[0 .. len + ellipsis.len];
}

test "mixer labels keep whole characters at width and buffer limits" {
    const measure = struct {
        fn f(text: []const u8) f32 {
            return @floatFromInt(std.unicode.utf8CountCodepoints(text) catch unreachable);
        }
    }.f;
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("démo", fitMeasured("démo", 4, &buf, measure));
    try std.testing.expectEqualStrings("dé…", fitMeasured("démo", 3, &buf, measure));
    try std.testing.expectEqualStrings("d…", fitMeasured("démo long", 9, buf[0..5], measure));
    try std.testing.expectEqualStrings("", fitMeasured("démo", 0, &buf, measure));
}

const chip_h: f32 = 20;

fn chipTop(origin_y: f32, height: f32) f32 {
    return origin_y + (height - 2 - chip_h) / 2;
}

fn stripWidth(number_w: f32) f32 {
    return @max(32, accent_bar_w + number_w + gui_style.space_xs);
}

test "four-digit track numbers have space on both sides of the strip" {
    try std.testing.expectEqual(32, stripWidth(16));
    try std.testing.expectEqual(32, stripWidth(24));
    try std.testing.expectEqual(40, stripWidth(32));
}

pub fn draw(app: anytype) void {
    app.core.tracksRowSync();
    const row_count = app.core.trackRows().len + 1;
    const tracks = app.core.session.project.tracks.items.len;
    const digits = if (tracks >= 1000) "0000" else if (tracks >= 100) "000" else "00";
    const strip_w = stripWidth(textWidth(digits));
    const available_height = zgui.getContentRegionAvail()[1];
    const row_height = std.math.clamp((available_height - zgui.getStyle().item_spacing[1] * @as(f32, @floatFromInt(row_count))) / @as(f32, @floatFromInt(row_count)), row_min_h, row_max_h);
    for (app.core.trackRows(), 0..) |row, display_row| {
        switch (row) {
            .track => |track_index| drawMixerRow(app, track_index, display_row, row_height, strip_w),
            .group => |group_index| drawGroupRow(app, group_index, display_row, row_height, strip_w),
        }
    }
    widgets.rule();
    drawMasterRow(app, row_height, strip_w);
}

/// Shared chrome for one row in the track overview: hit-test button,
/// state-colored background, cursor/visual outline, click-to-select. The
/// body background is always the neutral row tone - track/group/master
/// color lives only in the side strip's accent bar and the meter.
const RowChrome = struct {
    draw: zgui.DrawList,
    origin: [2]f32,
    width: f32,
    selected: bool,
    in_visual: bool,
    left_clicked: bool,
    right_clicked: bool,
};

fn rowSize(width: f32, height: f32) [2]f32 {
    return .{ @max(1, width - block_margin), height - 2 };
}

test "mixer row hit area excludes the right margin and the gap below" {
    const size = rowSize(928, row_min_h);
    try std.testing.expectEqual(rowRight(16, 928), 16 + size[0]);
    try std.testing.expectEqual(50, size[1]);
    try std.testing.expectEqual(62, rowSize(1408, row_max_h)[1]);
}

fn drawRowChrome(app: anytype, id: [:0]const u8, display_row: usize, in_visual: bool, height: f32) RowChrome {
    const width = zgui.getContentRegionAvail()[0];
    const origin = zgui.getCursorScreenPos();
    // The mixer row's mute/solo/arm badges sit inside this button's bounds
    // and are submitted after it - allowOverlap lets them still take hover
    // themselves instead of this larger, earlier button eating it first
    // (ImGui's default; see widgets.curveEditor's node buttons for the same
    // fix applied to the same problem).
    const size = rowSize(width, height);
    zgui.setNextItemAllowOverlap();
    const clicked = zgui.invisibleButton(id, .{ .w = size[0], .h = size[1] });
    const hovered = zgui.isItemHovered(.{});
    const right_clicked = hovered and zgui.isMouseClicked(.right);
    const selected = app.core.track_row == display_row;
    // `j`/`k` past the fold have to bring the viewport with them, or the
    // cursor walks into clipped content and the view looks stuck.
    scroll.noteFocusRow(selected, origin[1], size[1]);
    const draw_list = zgui.getWindowDrawList();
    const row_bg = if (hovered and !selected) theme.bg4 else theme.bg3;
    draw_list.addRectFilled(.{
        .pmin = origin,
        .pmax = .{ origin[0] + size[0], origin[1] + size[1] },
        .col = color(row_bg),
        .rounding = gui_style.item_rounding,
    });
    if (selected) drawTrackRowCursorUnderlay(draw_list, origin, width, height);
    if (clicked) app.core.setTrackRow(display_row);
    return .{
        .draw = draw_list,
        .origin = origin,
        .width = width,
        .selected = selected,
        .in_visual = in_visual,
        .left_clicked = clicked,
        .right_clicked = right_clicked,
    };
}

const TrackMouseAction = enum { instrument, piano, mute, fx, solo, replace_instrument, arm, preset };

fn trackMouseAction(right: bool, shift: bool, ctrl: bool, alt: bool) TrackMouseAction {
    if (alt) return if (right) .preset else .arm;
    if (ctrl) return if (right) .replace_instrument else .solo;
    if (shift) return if (right) .fx else .mute;
    return if (right) .piano else .instrument;
}

test "track mouse bindings cover both buttons and modifiers" {
    try std.testing.expectEqual(TrackMouseAction.instrument, trackMouseAction(false, false, false, false));
    try std.testing.expectEqual(TrackMouseAction.piano, trackMouseAction(true, false, false, false));
    try std.testing.expectEqual(TrackMouseAction.mute, trackMouseAction(false, true, false, false));
    try std.testing.expectEqual(TrackMouseAction.fx, trackMouseAction(true, true, false, false));
    try std.testing.expectEqual(TrackMouseAction.solo, trackMouseAction(false, false, true, false));
    try std.testing.expectEqual(TrackMouseAction.replace_instrument, trackMouseAction(true, false, true, false));
    try std.testing.expectEqual(TrackMouseAction.arm, trackMouseAction(false, false, false, true));
    try std.testing.expectEqual(TrackMouseAction.preset, trackMouseAction(true, false, false, true));
}

/// The left cap: a recessed `strip_w`-wide number cell with the row's
/// accent as a thin bar on its outer edge. Color identifies the track
/// without flooding the row; a full accent fill made every row a loud flat
/// block and fought the content drawn next to it.
const accent_bar_w: f32 = 4;

fn drawSideStrip(draw_list: zgui.DrawList, origin: [2]f32, height: f32, strip_w: f32, accent: [4]f32, comptime fmt: []const u8, args: anytype) void {
    draw_list.addRectFilled(.{
        .pmin = origin,
        .pmax = .{ origin[0] + strip_w, origin[1] + height - 2 },
        .col = color(theme.bg2),
        .rounding = gui_style.item_rounding,
        .flags = zgui.DrawFlags.round_corners_left,
    });
    draw_list.addRectFilled(.{
        .pmin = origin,
        .pmax = .{ origin[0] + accent_bar_w, origin[1] + height - 2 },
        .col = color(accent),
        .rounding = gui_style.item_rounding,
        .flags = zgui.DrawFlags.round_corners_left,
    });
    var buf: [8]u8 = undefined;
    const label = std.fmt.bufPrint(&buf, fmt, args) catch return;
    const size = zgui.calcTextSize(label, .{});
    const cell_x = origin[0] + accent_bar_w;
    draw_list.addText(.{ cell_x + (strip_w - accent_bar_w - size[0]) / 2, origin[1] + (height - 2 - size[1]) / 2 }, color(theme.fg2), "{s}", .{label});
}

/// The right-hand mixer block, pinned `block_margin` px from the true right
/// edge regardless of panel width and set off from the name column by a
/// hairline. It stays on the row's own surface so the drag frames inside it
/// keep their contrast. Callers draw their own content (gain/pan/meter/
/// badges) at coordinates relative to the returned x0.
fn drawInfoBlockBg(draw_list: zgui.DrawList, origin: [2]f32, width: f32, height: f32) f32 {
    const x0 = blockX0(origin[0], width);
    draw_list.addLine(.{
        .p1 = .{ x0, origin[1] + 8 },
        .p2 = .{ x0, origin[1] + height - 10 },
        .col = color(theme.line),
        .thickness = 1,
    });
    return x0;
}

fn drawMixerRow(app: anytype, track_index: u16, display_row: usize, height: f32, strip_w: f32) void {
    const track = app.core.session.project.tracks.items[track_index];
    const rack = app.core.session.racks.items[track_index];
    var id_buf: [32]u8 = undefined;
    const id = std.fmt.bufPrintZ(&id_buf, "mixer-row-{d}", .{track_index}) catch return;
    const accent = trackColor(track.color);
    const chrome = drawRowChrome(app, id, display_row, trackRowInVisual(&app.core, display_row), height);
    if (chrome.left_clicked or chrome.right_clicked) switch (trackMouseAction(
        chrome.right_clicked,
        zgui.isKeyDown(.mod_shift),
        zgui.isKeyDown(.mod_ctrl),
        zgui.isKeyDown(.mod_alt),
    )) {
        .instrument => app.core.openTrack(track_index),
        .piano => app.core.openStepEditor(track_index),
        .mute => app.core.apiSetTrackMuted(track_index, !track.muted),
        .fx => spectrum_ed.switchToTrack(&app.core, track_index),
        .solo => app.core.apiSetTrackSoloed(track_index, !track.soloed),
        .replace_instrument => app.core.openInstrumentPicker(track_index, true),
        .arm => app.core.apiSetTrackArmed(track_index, !app.core.session.isArmed(track_index)),
        .preset => @import("../../ui/editors/preset_picker.zig").openForTrack(&app.core, track_index),
    };
    const draw_list = chrome.draw;
    const origin = chrome.origin;
    const width = chrome.width;

    drawSideStrip(draw_list, origin, height, strip_w, accent, "{d:0>2}", .{track_index + 1});

    const grouped = if (track.group) |group| group < ws.engine.max_groups and app.core.session.groups[group] != null else false;
    const text_x = origin[0] + strip_w + gui_style.space_md + @as(f32, if (grouped) gui_style.space_md else 0);
    const rack_label: []const u8 = if (std.meta.activeTag(rack.instrument) == .empty) "-- empty --" else rack.label;
    const block_x0 = drawInfoBlockBg(draw_list, origin, width, height);
    var send_count: usize = 0;
    for (track.sends) |s| send_count += @intFromBool(s != null);
    var right = block_x0 - gui_style.space_md;
    if (send_count > 0) {
        var buf: [12]u8 = undefined;
        const sends = std.fmt.bufPrint(&buf, "\u{2192}{d}", .{send_count}) catch unreachable;
        const x = block_x0 - gui_style.space_sm - textWidth(sends);
        draw_list.addText(.{ x, chipTop(origin[1], height) + 2 }, color(theme.fg2), "{s}", .{sends});
        right = x - gui_style.space_sm;
    }
    drawRowLabels(chrome, height, text_x, right, track.name, rack_label, &rack.fx);
    const center_y = origin[1] + (height - 2) / 2;
    const controls_h = @max(badge_h, zgui.getFrameHeight());
    const stack = stackTops(center_y, height, controls_h, 2 * meter_bar_h + meter_gap);
    const controls_y = stack.controls;
    // Badges are shorter than a drag frame - center them on it so the whole
    // top line reads as one row rather than two heights sharing a baseline.
    const badge_y = controls_y + (controls_h - badge_h) / 2;

    const gain_before = track.gain_db;
    const gain = mixerDrag(.{
        .id = std.fmt.bufPrintZ(&id_buf, "##gain-{d}", .{track_index}) catch "##gain",
        .x = block_x0 + block_inset,
        .y = controls_y,
        .w = gain_w,
        .value = gain_before,
        .min = -60,
        .max = 12,
        .speed = 0.2,
        .default = 0,
        .cfmt = "%.1f dB",
    });
    if (gain.activated) app.beginTrackMixerEdit(track_index, .gain, gain_before);
    if (gain.changed) app.core.apiSetTrackGainDb(track_index, gain.value);
    if (gain.finished) app.finishTrackMixerEdit();

    const pan_before = track.pan;
    var pan_buf: [8]u8 = undefined;
    const pan = mixerDrag(.{
        .id = std.fmt.bufPrintZ(&id_buf, "##pan-{d}", .{track_index}) catch "##pan",
        .x = block_x0 + block_inset + gain_w + group_gap,
        .y = controls_y,
        .w = pan_w,
        .value = pan_before * 100,
        .min = -100,
        .max = 100,
        .speed = 0.5,
        .default = 0,
        .centered_fill = true,
        .cfmt = panFmt(&pan_buf, pan_before),
    });
    if (pan.activated) app.beginTrackMixerEdit(track_index, .pan, pan_before);
    if (pan.changed) app.core.apiSetTrackPan(track_index, pan.value / 100);
    if (pan.finished) app.finishTrackMixerEdit();

    meters.solidMeterBar(draw_list, .{ block_x0 + block_inset, stack.meter }, app.track_meter_hold_db[track_index], block_w - 2 * block_inset, meter_bar_h, meter_gap, accent);

    // Always three fixed slots (unlike the old read-only badges, which only
    // occupied space when already on) so each has a stable, clickable hit
    // zone regardless of state - solo/mute/arm toggle straight through the
    // same index-parameterized setters the Lua API uses, so a click here
    // stays in step with `:track-set`/wstudio.api.track_set and undoes the
    // same way a keyboard toggle does.
    var badge_id_buf: [40]u8 = undefined;
    if (drawTrackBadgeToggle(draw_list, std.fmt.bufPrintZ(&badge_id_buf, "solo-{d}", .{track_index}) catch "solo", badgeX(block_x0, 0), badge_y, .solo, track.soloed)) {
        app.core.apiSetTrackSoloed(track_index, !track.soloed);
    }
    if (drawTrackBadgeToggle(draw_list, std.fmt.bufPrintZ(&badge_id_buf, "mute-{d}", .{track_index}) catch "mute", badgeX(block_x0, 1), badge_y, .mute, track.muted)) {
        app.core.apiSetTrackMuted(track_index, !track.muted);
    }
    if (drawTrackBadgeToggle(draw_list, std.fmt.bufPrintZ(&badge_id_buf, "arm-{d}", .{track_index}) catch "arm", badgeX(block_x0, 2), badge_y, .arm, app.core.session.isArmed(track_index))) {
        app.core.apiSetTrackArmed(track_index, !app.core.session.isArmed(track_index));
    }
    drawTrackRowCursorOutline(chrome, height);
    // The badges above each moved the auto-layout cursor to their own small
    // absolute position via setCursorScreenPos, so without this the next
    // row's chrome would start right after the last badge (~30px down)
    // instead of after this row's real `height` - silently overlapping the
    // next row by the difference (its opaque background just painted over
    // the tail end of this one, every row, until the strip/block redesign
    // made the cut visible).
    zgui.setCursorScreenPos(.{ origin[0], origin[1] + height });
}

fn drawGroupRow(app: anytype, group_index: u8, display_row: usize, height: f32, strip_w: f32) void {
    const group = &app.core.session.groups[group_index].?;
    var id_buf: [32]u8 = undefined;
    const id = std.fmt.bufPrintZ(&id_buf, "group-row-{d}", .{group_index}) catch return;
    const chrome = drawRowChrome(app, id, display_row, trackRowInVisual(&app.core, display_row), height);
    if (chrome.left_clicked or chrome.right_clicked) switch (groupMouseAction(chrome.right_clicked)) {
        .fx => spectrum_ed.switchToGroup(&app.core, group_index),
        .fold => {
            app.core.setTrackRow(display_row);
            app.core.handleKey(.{ .char = 'z' }, app.core.now_ns);
        },
    };
    const draw_list = chrome.draw;
    const origin = chrome.origin;
    const width = chrome.width;
    const accent = theme.routing;

    drawSideStrip(draw_list, origin, height, strip_w, accent, "{s}", .{if (group.folded) icons.fold_closed else icons.fold_open});

    var member_count: usize = 0;
    for (app.core.session.project.tracks.items) |track| if (track.group == group_index) {
        member_count += 1;
    };
    const text_x = origin[0] + strip_w + gui_style.space_md;
    const block_x0 = drawInfoBlockBg(draw_list, origin, width, height);
    var name_buf: [512]u8 = undefined;
    var detail_buf: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "{d:0>2}  {s}", .{ group_index + 1, group.name }) catch group.name;
    const detail = std.fmt.bufPrint(&detail_buf, "group \u{00b7} {d} track{s}", .{ member_count, if (member_count == 1) "" else "s" }) catch unreachable;
    drawRowLabels(chrome, height, text_x, block_x0 - gui_style.space_md, name, detail, &group.fx);
    const center_y = origin[1] + (height - 2) / 2;
    const controls_h = @max(badge_h, zgui.getFrameHeight());
    const stack = stackTops(center_y, height, controls_h, 2 * meter_bar_h + meter_gap);
    const controls_y = stack.controls;
    const badge_y = controls_y + (controls_h - badge_h) / 2;

    const gain_before = group.gain_db;
    const gain = mixerDrag(.{
        .id = std.fmt.bufPrintZ(&id_buf, "##group-gain-{d}", .{group_index}) catch "##ggain",
        .x = block_x0 + block_inset,
        .y = controls_y,
        .w = gain_w,
        .value = gain_before,
        .min = -60,
        .max = 12,
        .speed = 0.2,
        .default = 0,
        .cfmt = "%.1f dB",
    });
    if (gain.activated) app.beginGroupGainEdit(group_index, gain_before);
    if (gain.changed) app.core.session.setGroupGain(group_index, gain.value);
    if (gain.finished) app.finishGroupGainEdit();

    // The engine's own post-FX, post-fader peak for this bus, so the meter
    // reads what the group actually sends to the mix rather than a guess
    // from its members.
    meters.solidMeterBar(draw_list, .{ block_x0 + block_inset, stack.meter }, app.group_meter_hold_db[group_index], block_w - 2 * block_inset, meter_bar_h, meter_gap, accent);

    // Same badge slots a track row gets, in the same two positions - both
    // the bus's own real flags now (App.doGroupSolo/doGroupMute,
    // group.soloed/group.muted). A group has no arm state, so the third
    // slot stays empty rather than shifting these two left out of line with
    // the track rows above.
    var badge_id_buf: [40]u8 = undefined;
    if (drawTrackBadgeToggle(draw_list, std.fmt.bufPrintZ(&badge_id_buf, "group-solo-{d}", .{group_index}) catch "gsolo", badgeX(block_x0, 0), badge_y, .solo, group.soloed)) {
        app.core.doGroupSolo(group_index);
    }
    if (drawTrackBadgeToggle(draw_list, std.fmt.bufPrintZ(&badge_id_buf, "group-mute-{d}", .{group_index}) catch "gmute", badgeX(block_x0, 1), badge_y, .mute, group.muted)) {
        app.core.doGroupMute(group_index);
    }
    drawTrackRowCursorOutline(chrome, height);
    // Matches drawMixerRow: the badges left the auto-layout cursor parked at
    // their own absolute position, so the next row has to be re-anchored or
    // it starts ~30px in and paints over the tail of this one.
    zgui.setCursorScreenPos(.{ origin[0], origin[1] + height });
}

fn drawMasterRow(app: anytype, height: f32, strip_w: f32) void {
    const chrome = drawRowChrome(app, "master-row", app.core.track_rows_len, false, height);
    if (chrome.left_clicked or chrome.right_clicked) spectrum_ed.switchToMaster(&app.core);
    const draw_list = chrome.draw;
    const origin = chrome.origin;
    const width = chrome.width;
    const accent = theme.audio;

    drawSideStrip(draw_list, origin, height, strip_w, accent, icons.master, .{});

    const text_x = origin[0] + strip_w + gui_style.space_md;
    const block_x0 = drawInfoBlockBg(draw_list, origin, width, height);
    drawRowLabels(chrome, height, text_x, block_x0 - gui_style.space_md, "MASTER", "bus", &app.core.session.master_fx);
    const center_y = origin[1] + (height - 2) / 2;
    // Master's bars are one px fatter than a track's; same centered stack.
    const master_meter_h: f32 = 2 * 5 + 3;
    const stack = stackTops(center_y, height, @max(badge_h, zgui.getFrameHeight()), master_meter_h);
    // Same fader gesture as a track/group row (drag, wheel, right-click to
    // 0 dB). Range matches `:vol`/`[`/`]`, and like them it isn't undoable.
    const master_gain = mixerDrag(.{
        .id = "##master-gain",
        .x = block_x0 + block_inset,
        .y = stack.controls,
        .w = gain_w,
        .value = app.core.master_gain_db,
        .min = -40,
        .max = 6,
        .speed = 0.2,
        .default = 0,
        .cfmt = "%.1f dB",
    });
    if (master_gain.changed) app.core.apiSetMasterGainDb(master_gain.value);
    // meter_hold_db is refreshed once per frame by chrome.zig's transport
    // draw (always runs first, see app.zig's App.draw) - reusing it here
    // keeps this meter in sync with the transport's LEVEL readout instead
    // of re-deriving its own peak-hold state from the raw peak.
    meters.solidMeterBar(draw_list, .{ block_x0 + block_inset, stack.meter }, app.meter_hold_db, block_w - 2 * block_inset, 5, 3, accent);
    drawTrackRowCursorOutline(chrome, height);
}

const GroupMouseAction = enum { fx, fold };

fn groupMouseAction(right: bool) GroupMouseAction {
    return if (right) .fold else .fx;
}

test "group row mouse bindings open FX and toggle folding" {
    try std.testing.expectEqual(GroupMouseAction.fx, groupMouseAction(false));
    try std.testing.expectEqual(GroupMouseAction.fold, groupMouseAction(true));
}

fn trackRowInVisual(core: anytype, display_row: usize) bool {
    if (core.modal.mode != .visual) return false;
    const anchor = core.tracks_visual_anchor orelse core.track_row;
    return display_row >= @min(anchor, core.track_row) and display_row <= @max(anchor, core.track_row);
}

fn drawTrackRowCursorUnderlay(draw_list: zgui.DrawList, origin: [2]f32, width: f32, height: f32) void {
    draw_list.addRectFilled(.{
        .pmin = .{ origin[0] + 1, origin[1] + 1 },
        .pmax = .{ rowRight(origin[0], width) - 1, origin[1] + height - 3 },
        .col = color(.{ theme.track_cursor[0], theme.track_cursor[1], theme.track_cursor[2], 0.08 }),
        .rounding = gui_style.item_rounding,
    });
}

/// Drawn after every row's content so the cursor remains visible across the
/// side strip and info block instead of being painted over by them. Hover
/// only lifts the row surface (see `drawRowChrome`): a second, differently
/// colored frame on the hovered row read as two competing cursors.
fn drawTrackRowCursorOutline(chrome: RowChrome, height: f32) void {
    if (!chrome.selected and !chrome.in_visual) return;
    const inset: f32 = 1;
    chrome.draw.addRect(.{
        .pmin = .{ chrome.origin[0] + inset, chrome.origin[1] + inset },
        .pmax = .{
            rowRight(chrome.origin[0], chrome.width) - inset,
            chrome.origin[1] + height - 2 - inset,
        },
        .col = color(if (chrome.selected) theme.track_cursor else theme.fg0),
        .rounding = gui_style.item_rounding,
        .thickness = 2,
    });
}

/// A fixed-position `badge_w` x `badge_h` badge that's always present (unlike the old
/// state-gated one), dim when off and lit with its accent when on -
/// clicking it toggles, returning whether this frame's click did.
fn drawTrackBadgeToggle(draw_list: zgui.DrawList, id: [:0]const u8, x: f32, y: f32, badge: enum { solo, mute, arm }, active: bool) bool {
    zgui.setCursorScreenPos(.{ x, y });
    _ = zgui.invisibleButton(id, .{ .w = badge_w, .h = badge_h });
    const activated = zgui.isItemActivated();
    const hovered = zgui.isItemHovered(.{});
    if (hovered) zgui.setMouseCursor(.hand);
    if (zgui.isItemHovered(.{ .for_tooltip = true }) and zgui.beginTooltip()) {
        zgui.textUnformatted(switch (badge) {
            .solo => if (active) "Clear solo" else "Solo",
            .mute => if (active) "Unmute" else "Mute",
            .arm => if (active) "Disarm track" else "Arm track for recording",
        });
        zgui.endTooltip();
    }
    const active_bg = if (badge == .solo) theme.rhythm else theme.danger;
    const bg = if (active) active_bg else if (hovered) theme.bg4 else theme.bg2;
    const fg = if (active) legibleOn(active_bg) else if (hovered) theme.fg1 else theme.fg3;
    draw_list.addRectFilled(.{ .pmin = .{ x, y }, .pmax = .{ x + badge_w, y + badge_h }, .col = color(bg), .rounding = gui_style.item_rounding });
    if (badge == .arm) {
        // Record arm uses a drawn dot so its weight matches neighboring
        // mute and solo glyphs instead of filling the whole em box.
        draw_list.addCircleFilled(.{ .p = .{ x + badge_w / 2, y + badge_h / 2 }, .r = 4, .col = color(fg) });
    } else {
        const label: []const u8 = if (badge == .mute) icons.mute else "S";
        const label_size = zgui.calcTextSize(label, .{});
        draw_list.addText(.{
            x + (badge_w - label_size[0]) / 2,
            y + (badge_h - label_size[1]) / 2,
        }, color(fg), "{s}", .{label});
    }
    return activated;
}

fn rowLabelLayout(left: f32, right: f32, text_w: f32, fx_w: f32) struct { width: f32, fx: f32 } {
    // Keep the usual FX column until a longer label needs the spare room.
    const gap = gui_style.space_md;
    const fx = @max(left + 160, @min(left + text_w + gap, right - fx_w));
    const end = if (fx_w == 0) right else @min(right, fx - gap);
    return .{ .width = @max(0, end - left), .fx = fx };
}

test "mixer labels share spare space with FX and stop before sends" {
    try std.testing.expectEqual(224, rowLabelLayout(64, 652, 93, 180).fx);
    try std.testing.expectEqual(380, rowLabelLayout(64, 652, 300, 180).fx);
    const long = rowLabelLayout(80, 652, 840, 240);
    try std.testing.expectEqual(652, long.fx + 240);
    try std.testing.expectEqual(long.fx, 80 + long.width + gui_style.space_md);
    try std.testing.expectEqual(572, rowLabelLayout(80, 652, 840, 0).width);
}

fn drawRowLabels(chrome: RowChrome, height: f32, left: f32, right: f32, name: []const u8, detail: []const u8, fx: *const ws.Fx) void {
    const draw_list = chrome.draw;
    const top = labelTops(chrome.origin[1], height);
    const y = chipTop(chrome.origin[1], height);
    const units = fx.units.items;
    var widths: [4]f32 = undefined;
    const shown = units[0..@min(units.len, widths.len)];
    var fx_w: f32 = 0;
    for (shown, 0..) |unit, i| {
        widths[i] = textWidth(spectrum_ed.stripLabel(unit.kind())) + 2 * gui_style.space_sm;
        if (i > 0) fx_w += gui_style.space_xs;
        fx_w += widths[i];
    }
    var count_buf: [24]u8 = undefined;
    const more = if (units.len > shown.len) std.fmt.bufPrint(&count_buf, "+{d}", .{units.len - shown.len}) catch unreachable else "";
    if (more.len > 0) fx_w += gui_style.space_xs + textWidth(more);

    const name_w = textWidth(name);
    gui_style.pushFont(.caption);
    const layout = rowLabelLayout(left, right, @max(name_w, textWidth(detail)), fx_w);
    var buf: [512]u8 = undefined;
    const caption = fitLabel(detail, layout.width, &buf);
    draw_list.addText(.{ left, top.detail }, color(theme.fg2), "{s}", .{caption});
    gui_style.popFont();
    const fitted_name = fitLabel(name, layout.width, &buf);
    draw_list.addText(.{ left, top.name }, color(if (chrome.selected) theme.fg0 else theme.fg1), "{s}", .{fitted_name});
    const mouse = zgui.getMousePos();
    if (mouse[0] >= left and mouse[0] < left + layout.width and zgui.isItemHovered(.{})) {
        if (fitted_name.ptr != name.ptr or caption.ptr != detail.ptr) showLabelTooltip(name, detail);
    }

    var x = layout.fx;
    for (shown, 0..) |unit, index| {
        const label = spectrum_ed.stripLabel(unit.kind());
        const chip_w = widths[index];
        if (x + chip_w > right) return;
        draw_list.addRectFilled(.{ .pmin = .{ x, y }, .pmax = .{ x + chip_w, y + chip_h }, .col = color(theme.bg2), .rounding = gui_style.item_rounding });
        draw_list.addText(.{ x + gui_style.space_sm, y + 2 }, color(if (unit.bypassed) theme.fg3 else gui_style.fxKindAccent(unit.kind())), "{s}", .{label});
        x += chip_w + gui_style.space_xs;
    }
    if (more.len > 0 and x + textWidth(more) <= right) draw_list.addText(.{ x, y + 2 }, color(theme.fg2), "{s}", .{more});
}

pub fn showLabelTooltip(name: []const u8, detail: []const u8) void {
    if (!zgui.beginTooltip()) return;
    defer zgui.endTooltip();
    zgui.pushTextWrapPos(480);
    defer zgui.popTextWrapPos();
    zgui.textUnformatted(name);
    zgui.textColored(theme.fg2, "{s}", .{detail});
}
