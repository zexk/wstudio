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
    const source = core.session.project.audioSource(region.source_id) orelse return;
    const channels: u64 = @max(source.channel_count, 1);
    const range = audio_ed.peakSampleRange(region.source_start_frame, region.source_length_frames, source.samples.len / channels, channels);
    widgets.sectionTitle("region", theme.audio);
    zgui.sameLine(.{ .spacing = gui_style.space_md });
    zgui.textDisabled("{d}/{d}", .{ core.audio_clip + 1, clips.len });
    zgui.sameLine(.{ .spacing = gui_style.space_sm });
    zgui.beginDisabled(.{ .disabled = clips.len < 2 });
    if (widgets.iconButton(icons.left ++ "##audio-prev", "Previous region  k")) core.handleKey(.{ .char = 'k' }, core.now_ns);
    zgui.sameLine(.{ .spacing = gui_style.space_xs });
    if (widgets.iconButton(icons.right ++ "##audio-next", "Next region  j")) core.handleKey(.{ .char = 'j' }, core.now_ns);
    zgui.endDisabled();
    zgui.sameLine(.{ .spacing = gui_style.space_md });
    zgui.textDisabled("take {d}/{d}", .{ region.takeNumber(), region.takeCount() });
    zgui.sameLine(.{ .spacing = gui_style.space_sm });
    zgui.beginDisabled(.{ .disabled = region.takeCount() < 2 });
    if (widgets.iconButton(icons.left ++ "##audio-take-prev", "Previous take  [")) core.handleKey(.{ .char = '[' }, core.now_ns);
    zgui.sameLine(.{ .spacing = gui_style.space_xs });
    if (widgets.iconButton(icons.right ++ "##audio-take-next", "Next take  ]")) core.handleKey(.{ .char = ']' }, core.now_ns);
    zgui.endDisabled();

    drawWaveform(app, source.samples[range.start..range.end]);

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
    if (zgui.button(if (region.reverse) "Play forward" else "Reverse", .{})) audio_ed.reverseSelected(core);
    zgui.sameLine(.{ .spacing = gui_style.space_sm });
    if (zgui.button("Import audio", .{})) core.handleKey(.{ .char = 'i' }, core.now_ns);
    zgui.sameLine(.{ .spacing = gui_style.space_sm });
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
    if (samples.len == 0) return;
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
