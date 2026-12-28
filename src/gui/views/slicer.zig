const std = @import("std");
const ws = @import("wstudio");
const zgui = @import("zgui");
const icons = @import("../../ui/icons.zig");
const style = @import("../style.zig");
const widgets = @import("../widgets.zig");
const step_grid = @import("step_grid.zig");
const sampler_view = @import("sampler.zig");
const commands = @import("../../ui/commands.zig");

const theme = &style.palette;

fn overviewHeight(available_h: f32, frame_h: f32, spacing: f32) f32 {
    // Two frames (title and toolbar), three item gaps, and one spacer on
    // either side of the overview. The grid needs a full bank of rows.
    const spare = available_h - step_grid.bank_h - 2 * frame_h - 5 * spacing;
    return if (spare < 40) 0 else @min(spare, 96);
}

test "GUI slicer fits the overview above a whole bank of grid rows" {
    try std.testing.expectEqual(57, overviewHeight(430, 25, 8));
    try std.testing.expectEqual(96, overviewHeight(530, 25, 8));
    try std.testing.expectEqual(0, overviewHeight(430, 36, 8));
}

pub fn draw(app: anytype) void {
    const track = app.core.slicer_track;
    if (track >= app.core.session.racks.items.len) return;
    const rack = app.core.session.racks.items[track];
    const slicer = switch (rack.instrument) {
        .slicer => |*s| s,
        else => {
            zgui.textDisabled("Select a slicer track", .{});
            return;
        },
    };
    if (!slicer.hasAudio()) {
        drawEmptyState(app);
        return;
    }
    drawSliceState(app, slicer);
    const overview_h = overviewHeight(zgui.getContentRegionAvail()[1], zgui.getFrameHeight(), zgui.getStyle().item_spacing[1]);
    if (overview_h > 0) {
        zgui.spacing();
        sampler_view.drawSliceOverview(app, slicer, overview_h);
    }
    zgui.spacing();
    widgets.sectionTitle("SLICE SEQUENCE", theme.focus);
    const snap = app.core.session.engine.uiSnapshot();
    const play_step: ?usize = if (snap.playing) slicer.currentStep() else null;
    step_grid.draw(
        .slicer,
        app,
        slicer,
        slicer.slice_count,
        slicer.step_count,
        app.core.slicer_grid.ticks(),
        play_step,
        &app.core.slicer_cursor,
        if (app.core.modal.mode == .visual) app.core.slicer_visual_anchor else null,
        app.core.slicer_visual_slice_anchor,
        app.core.slicer_visual_edit,
        &app.core.slicer_paint_state,
    );
}

fn drawEmptyState(app: anytype) void {
    const available = zgui.getContentRegionAvail();
    zgui.setCursorPos(.{
        zgui.getCursorPos()[0],
        zgui.getCursorPos()[1] + @max(24, (available[1] - 122) * 0.36),
    });
    if (widgets.emptyState(.{
        .id = "slicer-empty-state",
        .title = "NO AUDIO",
        .explanation = "Choose an audio file, then divide it into playable slices.",
        .shortcut = ":load",
        .action = "Load audio",
        .accent = theme.audio,
    })) widgets.openLoadCommand(app);
}

fn drawSliceState(app: anytype, slicer: *const ws.dsp.Slicer) void {
    if (slicer.slice_count == 0) {
        zgui.alignTextToFramePadding();
        zgui.textColored(theme.fg2, "No slices", .{});
        zgui.sameLine(.{ .spacing = 12 });
        if (zgui.button("Make 8 equal slices", .{})) commands.run(&app.core, "slice 8");
        zgui.sameLine(.{ .spacing = 6 });
        if (zgui.button("Detect transients", .{})) commands.run(&app.core, "chop");
        return;
    }
    const index = @min(app.core.slicer_cursor[0], slicer.slice_count - 1);
    const slice = slicer.slices[index];
    widgets.coloredValue(theme.audio, "SLICE {d:0>2}", .{index + 1});
    zgui.sameLine(.{ .spacing = 18 });
    zgui.text("cut {d:.3}-{d:.3}s   pitch {d:.1} st   stretch {d:.2}x   gain {d:.2}   pan {d:.2}", .{ slice.seconds(slice.start_norm, slicer.sample_rate), slice.seconds(slice.end_norm, slicer.sample_rate), slice.pitch_semitones, slice.stretch_ratio, slice.gain, slice.pan });
    zgui.sameLine(.{ .spacing = 18 });
    zgui.textColored(if (slice.reverse) theme.fg0 else theme.fg2, "{s}   choke {d}", .{ if (slice.reverse) "REVERSE" else "FORWARD", slicer.choke_group[index] });
}
