const std = @import("std");
const ws = @import("wstudio");
const gui_style = @import("../style.zig");
const widgets = @import("../widgets.zig");
const waveform = @import("../../ui/waveform.zig");
const plot = @import("../plot.zig");
const icons = @import("../../ui/icons.zig");
const audio_ed = @import("../../ui/editors/audio.zig");
const zgui = @import("zgui");

const theme = &gui_style.palette;

fn inlineDetails(width: f32, name_w: f32, details_w: f32) bool {
    return name_w + gui_style.space_md + details_w <= width;
}

test "GUI audio file details wrap before the gap runs off the right edge" {
    try std.testing.expect(inlineDetails(928, 412, 500));
    try std.testing.expect(!inlineDetails(928, 413, 500));
    try std.testing.expect(!inlineDetails(928, 1000, 500));
}

fn regionSamples(region: ws.Clip.AudioRegion, samples: []const f32, channel_count: u16) ?[]const f32 {
    const channels: u64 = @max(channel_count, 1);
    const range = audio_ed.peakSampleRange(region.source_start_frame, region.source_length_frames, samples.len / channels, channels);
    return if (range.start == range.end) null else samples[range.start..range.end];
}

test "GUI audio distinguishes a silent region from one with no source frames" {
    var region = ws.Clip.AudioRegion{ .source_id = 1, .source_start_frame = 1, .source_length_frames = 10 };
    const samples = [_]f32{ 0.5, 0.5, 0, 0 };
    try std.testing.expectEqualSlices(f32, &.{ 0, 0 }, regionSamples(region, &samples, 2).?);
    try std.testing.expectEqual(null, regionSamples(region, &.{}, 2));
    region.source_start_frame = 2;
    try std.testing.expectEqual(null, regionSamples(region, &samples, 2));
    region.source_length_frames = 0;
    try std.testing.expectEqual(null, regionSamples(region, &samples, 1));
}

// Region keys stop at either end. Take keys cycle through the alternates.
fn regionArrows(index: usize, count: usize) struct { previous: bool, next: bool } {
    return .{ .previous = index > 0, .next = index < count -| 1 };
}

test "GUI audio only enables region arrows with a neighbour" {
    const only = regionArrows(0, 1);
    try std.testing.expect(!only.previous and !only.next);
    const first = regionArrows(0, 3);
    try std.testing.expect(!first.previous and first.next);
    const middle = regionArrows(1, 3);
    try std.testing.expect(middle.previous and middle.next);
    const last = regionArrows(2, 3);
    try std.testing.expect(last.previous and !last.next);
}

pub fn draw(app: anytype) void {
    const core = &app.core;
    if (core.audio_track >= core.session.project.tracks.items.len or core.audio_track >= core.session.arrangement.lanes.items.len) return;
    const clips = core.session.arrangement.lanes.items[core.audio_track].clips.items;
    if (clips.len == 0) {
        if (widgets.emptyState(.{
            .id = "audio-empty-state",
            .title = "NO AUDIO REGIONS",
            .explanation = "Import an audio file to place it on this track.",
            .shortcut = "i",
            .action = "Import audio",
            .accent = theme.audio,
        })) core.handleKey(.{ .char = 'i' }, core.now_ns);
        return;
    }
    core.audio_clip = @min(core.audio_clip, clips.len - 1);
    const clip = clips[core.audio_clip];
    const region = clip.content.audio;
    widgets.sectionTitle("region", theme.audio);
    zgui.sameLine(.{ .spacing = gui_style.space_md });
    zgui.textColored(theme.fg2, "{d}/{d}", .{ core.audio_clip + 1, clips.len });
    zgui.sameLine(.{ .spacing = gui_style.space_sm });
    const arrows = regionArrows(core.audio_clip, clips.len);
    zgui.beginDisabled(.{ .disabled = !arrows.previous });
    if (widgets.iconButton(icons.left ++ "##audio-prev", "Previous region  k")) core.handleKey(.{ .char = 'k' }, core.now_ns);
    zgui.endDisabled();
    zgui.sameLine(.{ .spacing = gui_style.space_xs });
    zgui.beginDisabled(.{ .disabled = !arrows.next });
    if (widgets.iconButton(icons.right ++ "##audio-next", "Next region  j")) core.handleKey(.{ .char = 'j' }, core.now_ns);
    zgui.endDisabled();
    zgui.sameLine(.{ .spacing = gui_style.space_md });
    zgui.textColored(theme.fg2, "take {d}/{d}", .{ region.takeNumber(), region.takeCount() });
    zgui.sameLine(.{ .spacing = gui_style.space_sm });
    zgui.beginDisabled(.{ .disabled = region.takeCount() < 2 });
    if (widgets.iconButton(icons.left ++ "##audio-take-prev", "Previous take  [")) core.handleKey(.{ .char = '[' }, core.now_ns);
    zgui.sameLine(.{ .spacing = gui_style.space_xs });
    if (widgets.iconButton(icons.right ++ "##audio-take-next", "Next take  ]")) core.handleKey(.{ .char = ']' }, core.now_ns);
    zgui.endDisabled();

    // Keep navigation and track actions available when another take or
    // region is the only one with usable audio.
    const source = core.session.project.audioSource(region.source_id) orelse
        return drawUnavailable(core, region, "This region's audio source is missing.");
    const samples = regionSamples(region, source.samples, source.channel_count) orelse
        return drawUnavailable(core, region, "This region contains no audio from the source file.");
    drawWaveform(app, samples);

    const seconds = @as(f64, @floatFromInt(region.source_length_frames)) / @as(f64, @floatFromInt(@max(source.sample_rate, 1)));
    const name = std.fs.path.basename(source.path);
    var buf: [256]u8 = undefined;
    const details = std.fmt.bufPrint(&buf, "{d:.2} s  |  {d} Hz  |  {d} channel{s}  |  peak {d:.1} dBFS  |  gain {s}{d:.1} dB  |  stretch {d:.2}x{s}", .{
        seconds,
        source.sample_rate,
        source.channel_count,
        if (source.channel_count == 1) "" else "s",
        audio_ed.selectedPeakDb(core) orelse -120,
        if (region.gain_db >= 0) "+" else "",
        region.gain_db,
        region.stretch_ratio,
        if (region.reverse) "  |  reversed" else "",
    }) catch unreachable;
    const width = zgui.getContentRegionAvail()[0];
    zgui.textWrapped("{s}", .{name});
    if (inlineDetails(width, zgui.calcTextSize(name, .{})[0], zgui.calcTextSize(details, .{})[0]))
        zgui.sameLine(.{ .spacing = gui_style.space_md });
    zgui.pushStyleColor4f(.{ .idx = .text, .c = theme.fg2 });
    zgui.textWrapped("{s}", .{details});
    zgui.popStyleColor(.{});
    zgui.spacing();
    if (zgui.button("Normalize", .{})) audio_ed.normalizeSelected(core);
    zgui.sameLine(.{ .spacing = gui_style.space_sm });
    drawActions(core, region, true);
}

fn drawUnavailable(core: anytype, region: ws.Clip.AudioRegion, reason: []const u8) void {
    if (widgets.emptyState(.{
        .id = "audio-unavailable",
        .title = "AUDIO UNAVAILABLE",
        .explanation = reason,
        .shortcut = "i",
        .action = "Import audio",
        .accent = theme.audio,
    })) core.handleKey(.{ .char = 'i' }, core.now_ns);
    zgui.spacing();
    drawActions(core, region, false);
}

fn drawActions(core: anytype, region: ws.Clip.AudioRegion, show_import: bool) void {
    if (zgui.button(if (region.reverse) "Play forward" else "Reverse", .{})) audio_ed.reverseSelected(core);
    zgui.sameLine(.{ .spacing = gui_style.space_sm });
    if (show_import) {
        if (zgui.button("Import audio", .{})) core.handleKey(.{ .char = 'i' }, core.now_ns);
        zgui.sameLine(.{ .spacing = gui_style.space_sm });
    }
    if (zgui.button("Track effects", .{})) core.handleKey(.{ .char = 'x' }, core.now_ns);
    zgui.sameLine(.{ .spacing = gui_style.space_sm });
    if (zgui.button("Show in arrangement", .{})) core.handleKey(.{ .char = 'a' }, core.now_ns);
}

fn waveformClick(pressed: bool, right_clicked: bool, right_released: bool) ?zgui.MouseButton {
    // Both buttons activate the invisible button on release. The right
    // button has already run its action on press.
    if (right_clicked) return .right;
    if (pressed and !right_released) return .left;
    return null;
}

test "GUI audio right-click runs one action without also firing the left binding" {
    try std.testing.expectEqual(zgui.MouseButton.right, waveformClick(false, true, false).?);
    try std.testing.expectEqual(null, waveformClick(true, false, true));
    try std.testing.expectEqual(zgui.MouseButton.left, waveformClick(true, false, false).?);
    try std.testing.expectEqual(null, waveformClick(false, false, false));
}

fn drawWaveform(app: anytype, samples: []const f32) void {
    const width = zgui.getContentRegionAvail()[0];
    const height: f32 = 240;
    const origin = zgui.getCursorScreenPos();
    const pressed = zgui.invisibleButton("##audio-waveform", .{ .w = width, .h = height, .flags = .{ .mouse_button_left = true, .mouse_button_right = true } });
    const hovered = zgui.isItemHovered(.{});
    const right_clicked = hovered and zgui.isMouseClicked(.right);
    if (hovered) zgui.setMouseCursor(.hand);
    if (waveformClick(pressed, right_clicked, zgui.isMouseReleased(.right))) |button| audio_ed.runMouseAction(&app.core, audio_ed.mouseAction(
        button == .right,
        zgui.isKeyDown(.mod_shift),
        zgui.isKeyDown(.mod_ctrl),
        zgui.isKeyDown(.mod_alt),
    ));
    const draw_list = zgui.getWindowDrawList();
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + width, origin[1] + height }, .col = gui_style.color(theme.bg0), .rounding = gui_style.panel_rounding });
    var peaks: [2048]f32 = undefined;
    const count: usize = @min(@min(samples.len, peaks.len), @as(usize, @intFromFloat(@max(width, 1))));
    waveform.peakBucketsSampled(samples, peaks[0..count], 64);
    var peak: f32 = 0.000001;
    for (peaks[0..count]) |value| peak = @max(peak, value);
    const mid = origin[1] + height / 2;
    plot.axis(draw_list, .{ .x = origin[0], .y = origin[1], .w = width, .h = height }, 0.5);
    var wave = plot.Wave.begin(draw_list, mid);
    for (peaks[0..count], 0..) |value, i| {
        const x = origin[0] + width * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count));
        const h = value / peak * height * 0.46;
        wave.column(x, width / @as(f32, @floatFromInt(count)), h, theme.audio);
    }
}
