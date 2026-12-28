const std = @import("std");
const ws = @import("wstudio");
const zgui = @import("zgui");
const icons = @import("../../ui/icons.zig");
const format = @import("../../ui/format.zig");
const style = @import("../style.zig");
const widgets = @import("../widgets.zig");
const soundfont_ed = @import("../../ui/editors/soundfont.zig");

const theme = &style.palette;

pub fn draw(app: anytype) void {
    const track = app.core.soundfont_track;
    if (track >= app.core.session.racks.items.len) return;
    const is_acoustic = app.core.session.racks.items[track].instrument == .acoustic;
    const sf = switch (app.core.session.racks.items[track].instrument) {
        .soundfont, .acoustic => |*s| s,
        else => {
            zgui.textDisabled("Select a SoundFont track", .{});
            return;
        },
    };

    if (sf.presetCount() == 0) {
        // Acoustic only reaches this state when the bundled asset directory
        // couldn't be read, so it points at the bank picker, not a browser.
        widgets.sectionTitle(if (is_acoustic) "BANK" else "FONT", theme.audio);
        zgui.spacing();
        if (is_acoustic) {
            _ = widgets.emptyState(.{
                .id = "acoustic-empty-state",
                .title = "NO BANK LOADED",
                .explanation = "The bundled instrument library could not be read from disk.",
                .shortcut = "f",
                .accent = theme.audio,
            });
            return;
        }
        if (widgets.emptyState(.{
            .id = "soundfont-empty-state",
            .title = "NO SOUNDFONT LOADED",
            .explanation = "Choose a .sf2 file to play its presets on this track.",
            .shortcut = ":load",
            .action = "Load SoundFont",
            .accent = theme.audio,
        })) widgets.openLoadCommand(app);
        return;
    }

    // OUT before PROGRAM: the same order the TUI draws, which is also the
    // order `soundfont_param` steps through under j/k (gain, pan, transpose,
    // then preset).
    if (widgets.beginCard("soundfont-out", widgets.cardWidth(3), 0)) {
        widgets.sectionTitle("OUT", theme.focus);
        var flow = widgets.Flow.init(3);
        flow.cell();
        drawParam(app, track, sf, 0, "gain", "%.2f");
        flow.cell();
        drawParam(app, track, sf, 1, "pan", format.pan_cfmt);
        flow.cell();
        drawParam(app, track, sf, 2, "transpose", "%.0f st");
    }
    widgets.endCard();
    const card_h = zgui.getItemRectSize()[1];
    zgui.sameLine(.{ .spacing = 10 });
    if (widgets.beginCard("soundfont-program", 0, card_h)) {
        widgets.sectionTitle("PROGRAM", theme.focus);
        drawPresetRow(app, sf);
    }
    widgets.endCard();
}

fn stepPreset(app: anytype, step: i32) void {
    app.core.soundfont_param = 3;
    soundfont_ed.adjustParam(&app.core, step);
}

fn presetArrows(index: usize, count: usize) struct { prev: bool, next: bool } {
    return .{ .prev = index > 0, .next = index + 1 < count };
}

test "GUI SoundFont arrows are disabled for missing neighbours" {
    const only = presetArrows(0, 1);
    try std.testing.expect(!only.prev and !only.next);
    const first = presetArrows(0, 3);
    try std.testing.expect(!first.prev and first.next);
    const middle = presetArrows(1, 3);
    try std.testing.expect(middle.prev and middle.next);
    const last = presetArrows(2, 3);
    try std.testing.expect(last.prev and !last.next);
}

test "GUI SoundFont arrows stop at the ends and preserve queued clicks" {
    var app: @import("../app.zig").App = .{ .core = try @import("../../ui/app.zig").App.init(std.testing.allocator, std.Io.failing) };
    defer app.deinit();
    try app.core.session.setInstrument(0, .soundfont);
    app.core.openTrack(0);
    const sf = app.core.editingSoundfont().?;
    const presets = try std.testing.allocator.alloc(ws.dsp.soundfont.Preset, 3);
    for (presets, 0..) |*preset, i| {
        preset.* = .{ .name = @splat(0), .program = @intCast(i), .bank = 0, .regions = &.{} };
    }
    sf.font = .{ .allocator = std.testing.allocator, .sample_data = &.{}, .presets = presets };
    var block: [64]ws.types.Sample = undefined;
    app.core.session.engine.process(&block);
    stepPreset(&app, -1);
    app.core.session.engine.process(&block);
    try std.testing.expectEqual(0, sf.preset_index);
    stepPreset(&app, 1);
    stepPreset(&app, 1);
    app.core.session.engine.process(&block);
    try std.testing.expectEqual(2, sf.preset_index);
    stepPreset(&app, 1);
    app.core.session.engine.process(&block);
    try std.testing.expectEqual(2, sf.preset_index);
    try std.testing.expectEqual(3, app.core.soundfont_param);
}

fn drawPresetRow(app: anytype, sf: *ws.dsp.SoundfontPlayer) void {
    const count = sf.presetCount();
    const idx = sf.preset_index;
    const focused = app.core.soundfont_param == 3;
    widgets.coloredValue(if (focused) theme.focus else theme.fg0, "{s}  ({d}/{d})", .{ sf.presetName(), idx + 1, count });
    if (sf.presetBankProgram()) |bp| {
        zgui.textColored(theme.fg2, "bank {d}  prog {d}", .{ bp.bank, bp.program });
        if (sf.presetKeyRange()) |kr| {
            var lo_buf: [5]u8 = undefined;
            var hi_buf: [5]u8 = undefined;
            zgui.sameLine(.{ .spacing = 14 });
            zgui.textColored(theme.fg2, "keys {s}-{s}  ({d} region{s})", .{
                ws.midi.noteName(@intCast(@min(kr.lo, 127)), &lo_buf),
                ws.midi.noteName(@intCast(@min(kr.hi, 127)), &hi_buf),
                kr.region_count,
                if (kr.region_count == 1) "" else "s",
            });
        }
    }
    const arrows = presetArrows(idx, count);
    zgui.beginDisabled(.{ .disabled = !arrows.prev });
    if (widgets.iconButton(icons.prev ++ "##soundfont-preset-prev", "Previous preset  h")) {
        stepPreset(app, -1);
    }
    zgui.endDisabled();
    zgui.sameLine(.{});
    zgui.beginDisabled(.{ .disabled = !arrows.next });
    if (widgets.iconButton(icons.next ++ "##soundfont-preset-next", "Next preset  l")) {
        stepPreset(app, 1);
    }
    zgui.endDisabled();
    zgui.sameLine(.{ .spacing = 8 });
    if (zgui.button("Browse presets", .{})) app.core.handleKey(.{ .char = 'f' }, app.core.now_ns);
    zgui.sameLine(.{ .spacing = 8 });
    if (widgets.iconButton(icons.play ++ "##soundfont-preview", "Preview preset  a")) {
        app.core.handleKey(.{ .char = 'a' }, app.core.now_ns);
    }
}

fn setParam(app: anytype, track: u16, id: u8, value: f32) void {
    app.recordInstrumentEdit(track, id);
    _ = app.core.session.engine.setTrackParam(track, id, value);
    app.core.dirty = true;
}

fn paramRange(id: u8) [2]f32 {
    if (ws.dsp.SoundfontPlayer.findAutomatableParam(id)) |param| return param.range;
    return .{ 0, 1 };
}

fn drawParam(app: anytype, track: u16, sf: *ws.dsp.SoundfontPlayer, id: u8, label_text: []const u8, cfmt: [:0]const u8) void {
    var value = sf.paramValue(id) orelse return;
    const range = paramRange(id);
    var label_buf: [64]u8 = undefined;
    const label = std.fmt.bufPrintZ(&label_buf, "{s}##soundfont-{d}", .{ label_text, id }) catch return;
    const focused = app.core.soundfont_param == id;
    const result = widgets.stackedKnob(label_text, label, .{ .v = &value, .min = range[0], .max = range[1], .cfmt = cfmt, .accent = theme.focus, .focused = focused }, widgets.knobCellW(), if (focused) theme.focus else theme.fg2);
    if (result.changed) setParam(app, track, id, value);
    if (result.activated) app.core.soundfont_param = id;
    if (result.reset) {
        app.core.soundfont_param = id;
        soundfont_ed.resetMouseParam(&app.core);
    }
}
