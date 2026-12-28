const std = @import("std");
const ws = @import("wstudio");
const zgui = @import("zgui");
const icons = @import("../../ui/icons.zig");
const sampler_ed = @import("../../ui/editors/sampler.zig");
const waveform = @import("../../ui/waveform.zig");
const plot = @import("../plot.zig");
const style = @import("../style.zig");
const widgets = @import("../widgets.zig");
const scroll = @import("../scroll.zig");

const theme = &style.palette;
const min_waveform_h: f32 = 120;

/// Which waveform-overlay handle a drag is currently moving - region
/// start/end trim or a fade-in/out width. Lives on the GUI App so it
/// survives across frames while the mouse button is held.
pub const RegionHandle = enum { start, end, fade_in, fade_out };

fn regionHandleAt(mouse: [2]f32, top: f32, height: f32, trim: [2]f32, fades: ?[2]f32) ?RegionHandle {
    if (mouse[1] < top or mouse[1] >= top + height) return null;
    // At zero fade the dots sit on the trim lines. Only give the fade
    // priority near the top dots, leaving the rest of each line for trim.
    if (fades) |x| {
        const left = @abs(mouse[0] - x[0]);
        const right = @abs(mouse[0] - x[1]);
        if (@abs(mouse[1] - (top + 8)) <= 10 and @min(left, right) <= 8)
            return if (left <= right) .fade_in else .fade_out;
    }
    const left = @abs(mouse[0] - trim[0]);
    const right = @abs(mouse[0] - trim[1]);
    if (@min(left, right) > 8) return null;
    return if (left <= right) .start else .end;
}

test "GUI sampler picks the exposed halves of the trim and fade handles" {
    const edges = [2]f32{ 16, 944 };
    try std.testing.expectEqual(RegionHandle.start, regionHandleAt(.{ 13, 236 }, 125, 120, edges, edges).?);
    try std.testing.expectEqual(RegionHandle.end, regionHandleAt(.{ 947, 236 }, 125, 120, edges, edges).?);
    try std.testing.expectEqual(RegionHandle.fade_in, regionHandleAt(.{ 13, 133 }, 125, 120, edges, edges).?);
    try std.testing.expectEqual(RegionHandle.fade_out, regionHandleAt(.{ 947, 133 }, 125, 120, edges, edges).?);
    try std.testing.expectEqual(RegionHandle.start, regionHandleAt(.{ 16, 133 }, 125, 120, edges, null).?);
    try std.testing.expectEqual(RegionHandle.end, regionHandleAt(.{ 22, 185 }, 125, 120, .{ 16, 24 }, edges).?);
    try std.testing.expectEqual(null, regionHandleAt(.{ 16, 124 }, 125, 120, edges, edges));
    try std.testing.expectEqual(null, regionHandleAt(.{ 16, 245 }, 125, 120, edges, edges));
    try std.testing.expectEqual(null, regionHandleAt(.{ 25, 133 }, 125, 120, edges, edges));
}

/// The waveform pane yields its height to the module panels under it (see
/// scroll.PaneFit): they size to their own content, and a standalone sampler
/// shows one section more than a pad target does. Only one sampler target
/// draws per frame, so one fit is enough - the target is its key.
var pane_fit: scroll.PaneFit = .{};

pub fn draw(app: anytype) void {
    switch (app.core.sampler_target) {
        .sampler => drawStandalone(app),
        .drum => |track| drawPadTarget(app, track, .drum),
        .slice => |track| drawPadTarget(app, track, .slice),
    }
}

const PadTargetKind = enum { drum, slice };

/// The two editable targets this view can point at. Both expose the shared
/// dsp/pad.zig param ids 0-12; they differ in where a value is read from and
/// which engine param id a slider write maps to.
const Target = union(enum) {
    standalone: struct { sampler: *ws.dsp.Sampler, track: u16 },
    pad: struct { pad: *ws.dsp.Pad, track: u16, kind: PadTargetKind, index: u8, sample_rate: u32 },

    fn value(self: Target, id: u8) ?f32 {
        return switch (self) {
            .standalone => |t| t.sampler.paramValue(id),
            .pad => |t| ws.dsp.pad.paramValue(t.pad, id),
        };
    }

    fn track(self: Target) u16 {
        return switch (self) {
            .standalone => |t| t.track,
            .pad => |t| t.track,
        };
    }

    fn sampleRate(self: Target) u32 {
        return switch (self) {
            .standalone => |t| t.sampler.sample_rate,
            .pad => |t| t.sample_rate,
        };
    }

    fn padPtr(self: Target) *const ws.dsp.Pad {
        return switch (self) {
            .standalone => |t| &t.sampler.pad,
            .pad => |t| t.pad,
        };
    }

    fn durationSeconds(self: Target) f32 {
        return ws.dsp.pad.playDurationSeconds(self.padPtr(), self.sampleRate());
    }
};

/// Each card row's height from the last frame: the tallest card's content.
var section_row_heights: [sampler_ed.pad_sections.len + 1]f32 = @splat(0);

fn waveformHeight(fitted_h: f32, measured_below: f32, first_row_h: f32) f32 {
    // Until the first row has a real height, a full-height waveform makes
    // cursor follow scroll the bank selector out of the window on entry.
    if (first_row_h == 0 or measured_below < first_row_h) return min_waveform_h;
    return fitted_h;
}

test "GUI sampler waits for the card row before growing the waveform" {
    try std.testing.expectEqual(min_waveform_h, waveformHeight(305, 0, 0));
    try std.testing.expectEqual(min_waveform_h, waveformHeight(270, 35, 416));
    try std.testing.expectEqual(210, waveformHeight(210, 424, 416));
}

fn drawSharedSections(app: anytype, target: Target) void {
    const available = zgui.getContentRegionAvail()[0];
    const gap: f32 = 10;
    // Only the standalone sampler plays across the keyboard; a pad or slice
    // has no root note.
    const count = sampler_ed.pad_sections.len + @intFromBool(target == .standalone);
    const columns = sectionColumns(available, gap, widgets.cardWidth(2), count);
    const column_width = (available - gap * @as(f32, @floatFromInt(columns - 1))) / @as(f32, @floatFromInt(columns));
    var tallest: f32 = 0;
    for (0..count) |index| {
        const section = if (index < sampler_ed.pad_sections.len) sampler_ed.pad_sections[index] else sampler_ed.key_section;
        if (index % columns != 0) zgui.sameLine(.{ .spacing = gap });
        var child_buf: [32]u8 = undefined;
        const child_id = std.fmt.bufPrintZ(&child_buf, "sampler-module-{d}", .{index}) catch continue;
        // Marked before the card because a panel entirely off the fold is
        // skipped wholesale - nothing inside runs, its focused row's own
        // `noteFocusRow` included, which is the one case cursor-following is
        // for. A panel that does draw overwrites this with the real band.
        scroll.noteFocusRow(sectionHasParam(section, app.core.sampler_param), zgui.getCursorScreenPos()[1], 0);
        if (widgets.beginCard(child_id, column_width, section_row_heights[index / columns])) {
            widgets.sectionTitle(section.title, theme.focus);
            // The ADSR plot is the visual cue and the mouse surface; the four
            // knobs under it stay, same as the synth editor's envelopes -
            // that is where an exact value is read and where j/k land.
            if (section.kind == .envelope) drawAmpEnvelope(app, target);
            var flow = widgets.Flow.init(section.rows.len);
            for (section.rows) |row| {
                flow.cell();
                if (listOptions(row.id)) |options|
                    drawListParam(app, target, row, options)
                else
                    drawParam(app, target, row.id, row.label, row.gui_format);
            }
            tallest = @max(tallest, widgets.cardContentHeight());
        }
        widgets.endCard();
        if (index % columns == columns - 1 or index == count - 1) {
            // A row scrolled out of view measures nothing and keeps its height.
            if (tallest > 0) section_row_heights[index / columns] = tallest;
            tallest = 0;
        }
    }
}

/// The named options of a list-valued row, or null for a continuous one.
fn listOptions(id: u8) ?[]const []const u8 {
    return switch (id) {
        ws.dsp.pad.reverse_id => &.{ "off", "on" },
        ws.dsp.pad.gate_id => &.{ "one-shot", "gate", "retrigger" },
        ws.dsp.pad.loop_id => &.{ "off", "forward", "ping-pong" },
        ws.dsp.pad.warp_method_id => &.{ "beats", "tones" },
        ws.dsp.pad.mod_shape_id => &.{ "sine", "triangle", "saw", "square" },
        ws.dsp.pad.mod_dest_id => &.{ "off", "pitch", "gain", "pan", "filter" },
        ws.dsp.Sampler.mono_id => &.{ "poly", "mono" },
        else => null,
    };
}

fn sectionHasParam(section: sampler_ed.Section, cursor: u8) bool {
    for (section.rows) |row| {
        if (row.id == cursor) return true;
    }
    return false;
}

fn sectionColumns(available: f32, gap: f32, min_w: f32, count: usize) usize {
    return @min(count, @as(usize, @intFromFloat(@max(1, @floor((available + gap) / (min_w + gap))))));
}

test "GUI sampler rate covers the full modulation range" {
    var pad: ws.dsp.Pad = .{ .samples = &.{} };
    const target: Target = .{ .pad = .{ .pad = &pad, .track = 0, .kind = .drum, .index = 0, .sample_rate = 48_000 } };
    const range = paramRange(target, 15);
    ws.dsp.pad.setParamAbsolute(&pad, 15, 0);
    try std.testing.expectEqual(pad.mod_rate_hz, range[0]);
    ws.dsp.pad.setParamAbsolute(&pad, 15, 100);
    try std.testing.expectEqual(pad.mod_rate_hz, range[1]);
}

test "GUI sampler time ranges respect the pad and playback bounds" {
    var samples: [6000]f32 = @splat(0);
    var pad: ws.dsp.Pad = .{ .samples = &samples };
    const target: Target = .{ .pad = .{ .pad = &pad, .track = 0, .kind = .slice, .index = 0, .sample_rate = 1000 } };
    for ([_]u8{ 3, 4, 6, 10, 11 }) |id| {
        pad.samples = &samples;
        const spec = ws.dsp.Sampler.findAutomatableParam(id).?;
        try std.testing.expectEqual(spec.range, paramRange(target, id));
        pad.samples = samples[0..125];
        try std.testing.expectEqual([2]f32{ spec.range[0], 0.125 }, paramRange(target, id));
        pad.samples = &.{};
        try std.testing.expectEqual(spec.range, paramRange(target, id));
    }
    pad.samples = samples[0..1];
    pad.pitch_semitones = 12;
    try std.testing.expectEqual([2]f32{ 0.0005, 0.0005 }, paramRange(target, 6));
}

test "sampler sections add columns as space becomes available" {
    try std.testing.expectEqual(@as(usize, 1), sectionColumns(439, 10, 220, 5));
    try std.testing.expectEqual(@as(usize, 2), sectionColumns(660, 10, 220, 5));
    try std.testing.expectEqual(@as(usize, 3), sectionColumns(900, 10, 220, 5));
    try std.testing.expectEqual(@as(usize, 5), sectionColumns(1400, 10, 220, 5));
}

fn drawAmpEnvelope(app: anytype, target: Target) void {
    var attack = target.value(3) orelse return;
    var decay = target.value(4) orelse return;
    var sustain = target.value(5) orelse return;
    var release = target.value(6) orelse return;
    var curve = target.value(ws.dsp.pad.env_curve_id) orelse return;
    const a_range = paramRange(target, 3);
    const d_range = paramRange(target, 4);
    const r_range = paramRange(target, 6);

    const cursor = app.core.sampler_param;
    const focused_stage: ?u2 = if (cursor >= 3 and cursor <= 6) @intCast(cursor - 3) else null;

    const result = widgets.adsrEditor("adsr##sampler-target-env", .{
        .attack = &attack,
        .decay = &decay,
        .sustain = &sustain,
        .release = &release,
        .attack_range = a_range,
        .decay_range = d_range,
        .release_range = r_range,
        .curves = .{ &curve, &curve, &curve },
        .accent = theme.rhythm,
        .focused_stage = focused_stage,
    });
    if (result.changed[0]) setPadParam(app, target, 3, attack);
    if (result.changed[1]) setPadParam(app, target, 4, decay);
    if (result.changed[2]) setPadParam(app, target, 5, sustain);
    if (result.changed[3]) setPadParam(app, target, 6, release);
    if (result.curve_changed[0] or result.curve_changed[1] or result.curve_changed[2]) setPadParam(app, target, ws.dsp.pad.env_curve_id, curve);
    if (result.activated_stage) |stage| app.core.sampler_param = switch (stage) {
        0 => 3,
        1 => 4,
        2 => 5,
        else => 6,
    };
}

fn setPadParam(app: anytype, target: Target, id: u8, value: f32) void {
    const index: u8 = switch (target) {
        .standalone => 0,
        .pad => |t| t.index,
    };
    const engine_id = sampler_ed.engineParamId(app.core.sampler_target, index, id);
    app.recordInstrumentEdit(target.track(), engine_id);
    _ = app.core.session.engine.setTrackParam(target.track(), engine_id, value);
    app.core.dirty = true;
}

fn drawStandalone(app: anytype) void {
    const track = app.core.sampler_target.sampler;
    if (track >= app.core.session.racks.items.len) return;
    const sampler = switch (app.core.session.racks.items[track].instrument) {
        .sampler => |*s| s,
        else => {
            zgui.textDisabled("Select a sampler track", .{});
            return;
        },
    };
    const target: Target = .{ .standalone = .{ .sampler = sampler, .track = track } };
    widgets.sectionTitle("WAVEFORM", theme.audio);
    while (!sampler.pad_lock.tryLock()) std.atomic.spinLoopHint();
    const has_sample = sampler.pad.samples.len > 0;
    if (has_sample) drawWaveformRegion(app, target, sampler.pad.samples);
    sampler.pad_lock.unlock();
    if (!has_sample) {
        zgui.spacing();
        if (widgets.emptyState(.{
            .id = "sampler-empty-state",
            .title = "NO SAMPLE",
            .explanation = "Choose an audio file before editing trim, pitch, envelope, or output.",
            .shortcut = ":load",
            .action = "Load audio",
            .accent = theme.audio,
        })) widgets.openLoadCommand(app);
        return;
    }
    zgui.spacing();

    const below_top = zgui.getCursorPosY();
    drawSharedSections(app, target);
    pane_fit.settle(below_top, 0);
}

fn drawPadTarget(app: anytype, track: u16, kind: PadTargetKind) void {
    const empty_drum_hint = "Choose an audio file or press f in the browser for factory drums.";
    if (track >= app.core.session.racks.items.len) return;
    const index: u8 = if (kind == .drum) @intCast(app.core.drum_cursor[0]) else @intCast(app.core.slicer_cursor[0]);
    const full_sample = kind == .slice and app.core.session.racks.items[track].instrument.slicer.slice_count == 0;
    if (!full_sample) {
        drawTargetBank(app, track, kind, index);
        zgui.spacing();
    }
    const pad: *ws.dsp.Pad, const sample_rate: u32 = switch (kind) {
        .drum => blk: {
            const drum = switch (app.core.session.racks.items[track].instrument) {
                .drum_machine => |*d| d,
                else => return,
            };
            if (index >= drum.pads.len or drum.pads[index] == null) {
                drawPadEmptyState(app, "NO SAMPLE", empty_drum_hint);
                return;
            }
            break :blk .{ &drum.pads[index].?.pad, drum.sample_rate };
        },
        .slice => blk: {
            const slicer = switch (app.core.session.racks.items[track].instrument) {
                .slicer => |*s| s,
                else => return,
            };
            if (index >= slicer.slice_count and !(slicer.slice_count == 0 and slicer.hasAudio())) {
                drawPadEmptyState(app, "NO SLICE SELECTED", "Load and slice audio before editing a slice.");
                return;
            }
            break :blk .{ &slicer.slices[index], slicer.sample_rate };
        },
    };

    const target: Target = .{ .pad = .{ .pad = pad, .track = track, .kind = kind, .index = index, .sample_rate = sample_rate } };
    if (pad.samples.len == 0) {
        drawPadEmptyState(app, if (kind == .drum) "NO SAMPLE" else "NO AUDIO", if (kind == .drum) empty_drum_hint else "Choose an audio file before editing slice playback.");
        return;
    }
    widgets.sectionTitle("WAVEFORM", theme.audio);
    drawWaveformRegion(app, target, pad.samples);
    zgui.spacing();

    const below_top = zgui.getCursorPosY();
    drawSharedSections(app, target);
    pane_fit.settle(below_top, 1 + @as(u64, @intFromEnum(kind)));
}

fn drawTargetBank(app: anytype, track: u16, kind: PadTargetKind, selected: u8) void {
    const count: u8 = switch (kind) {
        .drum => ws.dsp.DrumMachine.max_pads,
        .slice => app.core.session.racks.items[track].instrument.slicer.slice_count,
    };
    const bank_count: u8 = @max(1, (count + 7) / 8);
    const bank: u8 = @min(selected / 8, bank_count - 1);
    const bank_start: u8 = bank * 8;
    widgets.sectionTitle(if (kind == .drum) "PAD BANK" else "SLICE MAP", if (kind == .drum) theme.rhythm else theme.audio);
    zgui.sameLine(.{ .spacing = style.space_md });
    zgui.textColored(theme.fg2, "bank {d}/{d}", .{ bank + 1, bank_count });
    zgui.sameLine(.{ .spacing = 8 });
    zgui.beginDisabled(.{ .disabled = bank == 0 });
    if (widgets.iconButton(icons.prev ++ "##target-bank-prev", "Previous bank")) setTargetIndex(app, kind, selected -| 8);
    zgui.endDisabled();
    zgui.sameLine(.{ .spacing = 4 });
    zgui.beginDisabled(.{ .disabled = bank + 1 >= bank_count });
    if (widgets.iconButton(icons.next ++ "##target-bank-next", "Next bank")) setTargetIndex(app, kind, @min(selected +| 8, count -| 1));
    zgui.endDisabled();
    const available = zgui.getContentRegionAvail()[0];
    const width = @max(72, (available - 7 * 6) / 8);
    for (0..8) |offset| {
        if (offset > 0) zgui.sameLine(.{ .spacing = 6 });
        const index: u8 = bank_start + @as(u8, @intCast(offset));
        const exists = index < count and switch (kind) {
            .drum => app.core.session.racks.items[track].instrument.drum_machine.pads[index] != null,
            .slice => true,
        };
        var label_buf: [48]u8 = undefined;
        const name: []const u8 = if (index >= count) "" else switch (kind) {
            .drum => app.core.session.racks.items[track].instrument.drum_machine.padName(index),
            .slice => blk: {
                const slicer = &app.core.session.racks.items[track].instrument.slicer;
                break :blk std.fmt.bufPrint(&label_buf, "{d:.2}s", .{slicer.slices[index].seconds(slicer.slices[index].start_norm, slicer.sample_rate)}) catch "";
            },
        };
        var id_buf: [24]u8 = undefined;
        const id = std.fmt.bufPrintZ(&id_buf, "##target-{d}", .{index}) catch continue;
        const active = index == selected;
        zgui.beginDisabled(.{ .disabled = index >= count });
        const accent = if (kind == .drum) theme.rhythm else theme.audio;
        var number_buf: [8]u8 = undefined;
        const lines = [2][]const u8{ std.fmt.bufPrint(&number_buf, "{d:0>2}", .{index + 1}) catch "", if (name.len > 0) name else "--" };
        if (widgets.choiceButtonLines(id, lines, active, accent, .{ .w = width, .h = 46, .idle_ink = if (exists) theme.fg1 else theme.fg2 })) setTargetIndex(app, kind, index);
        zgui.endDisabled();
    }
    drawTargetSummary(app, track, kind, selected);
}

fn setTargetIndex(app: anytype, kind: PadTargetKind, index: u8) void {
    switch (kind) {
        .drum => app.core.drum_cursor[0] = index,
        .slice => app.core.slicer_cursor[0] = index,
    }
}

fn drawTargetSummary(app: anytype, track: u16, kind: PadTargetKind, selected: u8) void {
    zgui.pushStyleColor4f(.{ .idx = .text, .c = theme.fg2 });
    defer zgui.popStyleColor(.{});
    switch (kind) {
        .drum => {
            const drum = &app.core.session.racks.items[track].instrument.drum_machine;
            const sampler = if (drum.pads[selected]) |*pad| pad else {
                zgui.text("pad {d}  empty  |  :load adds a sample", .{selected + 1});
                return;
            };
            const seconds = @as(f32, @floatFromInt(sampler.pad.samples.len)) / @as(f32, @floatFromInt(@max(drum.sample_rate, 1)));
            zgui.text("{s}  |  {d:.2}s  |  choke ", .{ sampler.clipName(), seconds });
            zgui.sameLine(.{ .spacing = 0 });
            if (drum.choke_group[selected] == 0)
                zgui.text("off", .{})
            else
                zgui.text("group {d}", .{drum.choke_group[selected]});
            zgui.sameLine(.{ .spacing = 0 });
            if (drum.pad_len[selected] == 0)
                zgui.text("  |  loop follows pattern", .{})
            else
                zgui.text("  |  loop {d}/{d} steps", .{ drum.pad_len[selected], drum.step_count });
        },
        .slice => {
            const slicer = &app.core.session.racks.items[track].instrument.slicer;
            if (selected >= slicer.slice_count) return;
            const slice = slicer.slices[selected];
            zgui.text("source {d:.3}-{d:.3}s  |  length {d:.3}s  |  choke ", .{
                slice.seconds(slice.start_norm, slicer.sample_rate),
                slice.seconds(slice.end_norm, slicer.sample_rate),
                slice.seconds(slice.end_norm - slice.start_norm, slicer.sample_rate),
            });
            zgui.sameLine(.{ .spacing = 0 });
            if (slicer.choke_group[selected] == 0)
                zgui.text("off", .{})
            else
                zgui.text("group {d}", .{slicer.choke_group[selected]});
        },
    }
}

fn drawPadEmptyState(app: anytype, title: []const u8, explanation: []const u8) void {
    widgets.sectionTitle("WAVEFORM", theme.audio);
    zgui.spacing();
    if (widgets.emptyState(.{
        .id = "sampler-pad-empty-state",
        .title = title,
        .explanation = explanation,
        .shortcut = ":load",
        .action = "Load sample",
        .accent = theme.audio,
    })) widgets.openLoadCommand(app);
}

fn isTimeParam(id: u8) bool {
    return id == 3 or id == 4 or id == 6 or id == 10 or id == 11;
}

// Slider bounds come from the dsp-side spec table so they can never drift
// from what setParamAbsolute actually clamps to. The shared pad ids are the
// same params the standalone sampler routes to dsp/pad.zig, so one table
// covers both targets. Root note and modulation rate are not automatable.
fn paramRange(target: Target, id: u8) [2]f32 {
    if (ws.dsp.Sampler.findAutomatableParam(id)) |param| {
        if (isTimeParam(id) and target.padPtr().samples.len != 0 and target.sampleRate() != 0) {
            const upper = @min(param.range[1], target.durationSeconds());
            return .{ @min(param.range[0], upper), upper };
        }
        return param.range;
    }
    if (id == ws.dsp.pad.mod_rate_id) return ws.dsp.pad.mod_rate_range;
    if (id == ws.dsp.Sampler.root_note_id) return .{ 0, 127 };
    return .{ 0, 1 };
}

fn drawParam(app: anytype, target: Target, id: u8, label_text: []const u8, format: [:0]const u8) void {
    var value = target.value(id) orelse return;
    const curve_id = sampler_ed.curveParam(id);
    var curve = if (curve_id) |cid| target.value(cid) orelse 0 else 0;
    const range = paramRange(target, id);
    var label_buf: [64]u8 = undefined;
    const label = std.fmt.bufPrintZ(&label_buf, "{s}##sampler-target-{d}", .{ label_text, id }) catch return;
    const focused = app.core.sampler_param == id;
    const is_time = isTimeParam(id);
    // Region edges are stored as fractions of the clip but nudged in time.
    var seconds_buf: [24]u8 = undefined;
    const seconds: ?[]const u8 = if (id <= 1)
        std.fmt.bufPrint(&seconds_buf, "{d:.3} s", .{target.padPtr().seconds(value, target.sampleRate())}) catch null
    else
        null;
    const result = widgets.stackedKnob(label_text, label, .{
        .v = &value,
        .display = seconds,
        .modifier_v = if (curve_id != null) &curve else null,
        .min = range[0],
        .max = range[1],
        .cfmt = format,
        .accent = theme.focus,
        .focused = focused,
        .logarithmic = is_time and range[0] > 0,
        .skew = if (is_time and range[0] == 0) 3 else 1,
    }, widgets.knobCellW(), if (focused) theme.focus else theme.fg2);
    if (result.changed) setPadParam(app, target, id, value);
    if (result.modifier_changed) setPadParam(app, target, curve_id.?, curve);
    if (result.activated) app.core.sampler_param = id;
    if (result.reset) {
        app.core.sampler_param = id;
        sampler_ed.resetMouseParam(&app.core);
    }
}

fn stepListParam(app: anytype, id: u8, delta: i8) void {
    if (delta == 0) return;
    app.core.sampler_param = id;
    sampler_ed.adjustParam(&app.core, delta);
}

test "GUI sampler steppers cycle the same options as keyboard nudges" {
    var app: @import("../app.zig").App = .{ .core = try @import("../../ui/app.zig").App.init(std.testing.allocator, std.Io.failing) };
    defer app.deinit();
    try app.core.session.setInstrument(0, .sampler);
    app.core.openTrack(0);
    const sampler = app.core.editingSampler().?;
    const target: Target = .{ .standalone = .{ .sampler = sampler, .track = 0 } };
    var block: [64]ws.types.Sample = undefined;
    app.core.session.engine.process(&block);
    for ([_]u8{ ws.dsp.pad.gate_id, ws.dsp.pad.loop_id, ws.dsp.pad.mod_shape_id, ws.dsp.pad.mod_dest_id }) |id| {
        sampler.setParamAbsolute(id, 0);
        const last: f32 = @floatFromInt(listOptions(id).?.len - 1);
        stepListParam(&app, id, -1);
        app.core.session.engine.process(&block);
        try std.testing.expectEqual(last, target.value(id).?);
        stepListParam(&app, id, 1);
        app.core.session.engine.process(&block);
        try std.testing.expectEqual(0, target.value(id).?);
        try std.testing.expectEqual(id, app.core.sampler_param);
    }
}

/// Two options show both as a switch; longer lists step through a box, the
/// same split the synth and FX editors make.
fn drawListParam(app: anytype, target: Target, row: sampler_ed.ParamRow, labels: []const []const u8) void {
    const value = target.value(row.id) orelse return;
    const idx: usize = @min(@as(usize, @intFromFloat(@max(@round(value), 0))), labels.len - 1);
    var id_buf: [48]u8 = undefined;
    const id = std.fmt.bufPrintZ(&id_buf, "##sampler-list-{d}", .{row.id}) catch return;
    const focused = app.core.sampler_param == row.id;
    if (labels.len != 2) {
        stepListParam(app, row.id, widgets.stepperCell(row.label, id, labels[idx], theme.focus, focused, 0));
        return;
    }
    const next = widgets.segmentedCell(row.label, id, labels, idx, theme.focus, focused, 0) orelse idx;
    if (next != idx) {
        app.core.sampler_param = row.id;
        setPadParam(app, target, row.id, @floatFromInt(next));
    }
}

/// Waveform tint per frequency band, the GUI half of views/slicer.zig's and
/// the TUI's own mapping: modulation (warm) for lows, the audio accent for
/// the body, rhythm for air. Reusing named theme roles rather than raw RGB
/// keeps the pane readable under every shipped theme.
pub fn bandColor(band: waveform.Band) [4]f32 {
    return switch (band) {
        .low => theme.modulation,
        .mid => theme.audio,
        .high => theme.rhythm,
    };
}

// A terminal can only show region bounds as numbers; dragging the trim
// points against the actual waveform shape is GUI-only. Start/end share
// param ids 0/1 across every target the `Target` union covers, so one
// drag implementation serves the standalone sampler and both pad kinds.
fn drawWaveformRegion(app: anytype, target: Target, samples: []const f32) void {
    if (samples.len == 0) {
        zgui.textDisabled("No sample loaded.", .{});
        return;
    }
    const start = target.value(0) orelse 0;
    const end = target.value(1) orelse 1;

    const width = zgui.getContentRegionAvail()[0];
    const height = waveformHeight(pane_fit.height(min_waveform_h), pane_fit.below, section_row_heights[0]);
    const origin = zgui.getCursorScreenPos();
    _ = zgui.invisibleButton("##waveform-region", .{ .w = width, .h = height });
    const hovered = zgui.isItemHovered(.{});
    const mouse = zgui.getMousePos();
    const draw_list = zgui.getWindowDrawList();
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + width, origin[1] + height }, .col = style.color(theme.bg0), .rounding = style.panel_rounding });

    // Pitch and stretch change how long the region plays, so the region is
    // drawn on its warped timeline while the trim markers stay put on the
    // source columns they trim (ui/waveform.zig).
    const scale = waveform.timeScale(target.value(2) orelse 0, target.value(12) orelse 1);
    const played_end = waveform.playedEndNorm(start, end, scale);
    const sample_rate = target.sampleRate();
    const total_f: f32 = @floatFromInt(samples.len);
    const sr_f: f32 = @floatFromInt(@max(sample_rate, 1));
    const fade_in_norm = std.math.clamp((target.value(10) orelse 0) * sr_f / total_f, 0, played_end - start);
    const fade_out_norm = std.math.clamp((target.value(11) orelse 0) * sr_f / total_f, 0, played_end - start);
    const fade_curve = target.value(ws.dsp.pad.fade_curve_id) orelse 0;

    // One bucket per pixel column. A fixed bucket count drew the pane as a
    // comb - 512 one-pixel lines spread over a 1400px pane left two blank
    // pixels between every column, which reads as a dotted sketch of the
    // waveform rather than the waveform.
    var overview: [2048]f32 = undefined;
    var bands: [2048]waveform.Band = undefined;
    const columns: usize = @intFromFloat(@max(width, 1));
    const count = @min(@min(samples.len, overview.len), columns);
    @memset(overview[0..count], 0);
    @memset(bands[0..count], .mid);
    const slicer = slicerForTarget(app, target);
    if (slicer) |sl| {
        sliceBuckets(sl, overview[0..count], bands[0..count]);
        updateSliceGlow(app, sl);
    } else {
        waveform.peakBucketsWarped(samples, overview[0..count], start, end, scale);
        waveform.bandBuckets(samples, bands[0..count], target.sampleRate(), start, end, scale);
    }
    const mid_y = origin[1] + height / 2;
    const start_x = origin[0] + start * width;
    const end_x = origin[0] + end * width;
    const played_end_x = origin[0] + played_end * width;
    const column_w = width / @as(f32, @floatFromInt(count));
    var wave = plot.Wave.begin(draw_list, mid_y);
    for (overview[0..count], 0..) |peak, i| {
        const x = origin[0] + width * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count));
        const norm = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count));
        const in_region = x >= start_x - 0.5 and x <= played_end_x + 0.5;
        var fade_gain = @min(
            ws.dsp.pad.curvedRamp(@floatCast(norm - start), fade_in_norm, fade_curve),
            ws.dsp.pad.curvedRamp(@floatCast(played_end - norm), fade_out_norm, fade_curve),
        );
        var line_color = if (in_region) bandColor(bands[i]) else [4]f32{ theme.fg3[0], theme.fg3[1], theme.fg3[2], 0.55 };
        if (slicer) |sl| if (sliceColumn(app, sl, norm, bands[i])) |column| {
            fade_gain = column.gain;
            line_color = column.color;
        };
        const h = @max(1, peak * fade_gain * height / 2 * 0.94);
        wave.column(x, column_w, h, line_color);
    }
    draw_list.addLine(.{ .p1 = .{ origin[0], mid_y }, .p2 = .{ origin[0] + width, mid_y }, .col = style.color(theme.line), .thickness = 1 });

    if (slicer == null and start > 0) draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ start_x, origin[1] + height }, .col = style.color(.{ theme.bg0[0], theme.bg0[1], theme.bg0[2], 0.6 }) });
    if (slicer == null and played_end < 1) draw_list.addRectFilled(.{ .pmin = .{ played_end_x, origin[1] }, .pmax = .{ origin[0] + width, origin[1] + height }, .col = style.color(.{ theme.bg0[0], theme.bg0[1], theme.bg0[2], 0.6 }) });
    if (slicer) |sl| drawSliceBoundaries(sl, target.pad.index, draw_list, origin, width, height, true);

    const fade_in_x = origin[0] + (start + fade_in_norm) * width;
    const fade_out_x = origin[0] + (played_end - fade_out_norm) * width;
    // At either end the dots straddle the invisible button's edge.
    const in_margin = (mouse[0] < origin[0] or mouse[0] >= origin[0] + width) and zgui.isWindowHovered(.{});
    const over = if (hovered or in_margin)
        regionHandleAt(mouse, origin[1], height, .{ start_x, end_x }, if (sample_rate > 0) .{ fade_in_x, fade_out_x } else null)
    else
        null;
    if (over != null and zgui.isMouseClicked(.left)) app.waveform_drag = over;
    const hot = app.waveform_drag orelse over;
    if (hot != null) zgui.setMouseCursor(.resize_ew);
    drawFadeLine(draw_list, start_x, fade_in_x, origin[1], mid_y, theme.focus, hot == .fade_in, fade_curve);
    drawFadeLine(draw_list, played_end_x, fade_out_x, origin[1], mid_y, theme.focus, hot == .fade_out, fade_curve);
    drawRegionHandle(draw_list, start_x, origin[1], height, theme.rhythm, hot == .start);
    drawRegionHandle(draw_list, end_x, origin[1], height, theme.rhythm, hot == .end);

    if (app.waveform_drag) |handle| {
        if (zgui.isMouseDown(.left)) {
            const norm = std.math.clamp((mouse[0] - origin[0]) / width, 0, 1);
            switch (handle) {
                .start, .end => {
                    const id: u8 = if (handle == .start) 0 else 1;
                    setPadParam(app, target, id, norm);
                    app.core.sampler_param = id;
                },
                .fade_in, .fade_out => if (sample_rate > 0 and total_f > 0) {
                    const pos = std.math.clamp(norm, start, played_end);
                    const frac = if (handle == .fade_in) pos - start else played_end - pos;
                    const id: u8 = if (handle == .fade_in) 10 else 11;
                    const seconds = @max(0.0, frac) * total_f / sr_f;
                    setPadParam(app, target, id, seconds);
                    app.core.sampler_param = id;
                },
            }
            app.core.dirty = true;
        } else {
            app.waveform_drag = null;
        }
    }

    const clip_s = total_f / sr_f;
    zgui.textColored(theme.fg2, "region {d:.3}-{d:.3}s of {d:.2}s", .{ start * clip_s, end * clip_s, clip_s });
    zgui.sameLine(.{});
    widgets.hoverHelp("Drag markers to trim; drag fade dots to shape fades");
}

fn slicerForTarget(app: anytype, target: Target) ?*const ws.dsp.Slicer {
    const pad_target = switch (target) {
        .pad => |pad| pad,
        else => return null,
    };
    if (pad_target.kind != .slice or pad_target.track >= app.core.session.racks.items.len) return null;
    return switch (app.core.session.racks.items[pad_target.track].instrument) {
        // Unsliced, the pad is the whole sample and draws like a sampler's.
        .slicer => |*slicer| if (slicer.slice_count > 0) slicer else null,
        else => null,
    };
}

fn updateSliceGlow(app: anytype, slicer: *const ws.dsp.Slicer) void {
    const now = std.Io.Timestamp.now(app.core.io, .awake).nanoseconds;
    const elapsed: f32 = if (app.waveform_glow_last_ns == 0) 0 else @floatCast(@as(f64, @floatFromInt(now - app.waveform_glow_last_ns)) / std.time.ns_per_s);
    app.waveform_glow_last_ns = now;
    const dt = std.math.clamp(elapsed, 0, 0.1);
    for (&app.waveform_slice_glow, 0..) |*glow, index| {
        const target: f32 = if (index < slicer.slice_count and slicer.slicePlaying(@intCast(index))) 1 else 0;
        const speed: f32 = if (target > glow.*) 12 else 4;
        glow.* += (target - glow.*) * @min(1, dt * speed);
    }
}

fn sliceBuckets(sl: *const ws.dsp.Slicer, overview: []f32, bands: []waveform.Band) void {
    for (sl.slices[0..sl.slice_count]) |slice| waveform.fixedRegionBuckets(
        sl.samples,
        overview,
        bands,
        sl.sample_rate,
        slice.start_norm,
        slice.end_norm,
        waveform.timeScale(slice.pitch_semitones, slice.stretch_ratio),
    );
}

const SliceColumn = struct { gain: f32, color: [4]f32 };

/// Level and tint of a waveform column at `norm`, from the first slice that
/// covers it: its fades, its warped length, and its glow while it plays.
fn sliceColumn(app: anytype, sl: *const ws.dsp.Slicer, norm: f32, band: waveform.Band) ?SliceColumn {
    const per_second = @as(f32, @floatFromInt(sl.sample_rate)) / @as(f32, @floatFromInt(@max(sl.samples.len, 1)));
    for (sl.slices[0..sl.slice_count], 0..) |slice, index| {
        if (norm < slice.start_norm or norm >= slice.end_norm) continue;
        const scale = waveform.timeScale(slice.pitch_semitones, slice.stretch_ratio);
        const end = @min(slice.end_norm, waveform.playedEndNorm(slice.start_norm, slice.end_norm, scale));
        const fade_in = std.math.clamp(slice.fade_in_s * per_second, 0, end - slice.start_norm);
        const fade_out = std.math.clamp(slice.fade_out_s * per_second, 0, end - slice.start_norm);
        var tint = if (norm < end) bandColor(band) else [4]f32{ theme.fg3[0], theme.fg3[1], theme.fg3[2], 0.55 };
        const glow = app.waveform_slice_glow[index];
        for (0..3) |channel| tint[channel] += (theme.focus[channel] - tint[channel]) * glow;
        return .{
            .gain = @min(
                ws.dsp.pad.curvedRamp(@floatCast(norm - slice.start_norm), fade_in, slice.fade_curve),
                ws.dsp.pad.curvedRamp(@floatCast(end - norm), fade_out, slice.fade_curve),
            ),
            .color = tint,
        };
    }
    return null;
}

fn sliceAt(slices: []const ws.dsp.Pad, selected: usize, norm: f32) ?usize {
    for (1..slices.len + 1) |offset| {
        const index = (selected + offset) % slices.len;
        const slice = &slices[index];
        if (norm >= slice.start_norm and norm < slice.end_norm) return index;
    }
    return null;
}

test "GUI slice overview previews the next overlapping slice and skips gaps" {
    const slices = [_]ws.dsp.Pad{
        .{ .samples = &.{}, .start_norm = 0.5, .end_norm = 1 },
        .{ .samples = &.{}, .start_norm = 0.25, .end_norm = 0.75 },
    };
    try std.testing.expectEqual(null, sliceAt(&.{}, 0, 0.5));
    try std.testing.expectEqual(null, sliceAt(&slices, 0, 0.1));
    try std.testing.expectEqual(1, sliceAt(&slices, 0, 0.5).?);
    try std.testing.expectEqual(0, sliceAt(&slices, 1, 0.5).?);
    try std.testing.expectEqual(0, sliceAt(&slices, 0, 0.75).?);
}

/// The whole clip with its cuts, for the slicer grid. A click selects the
/// slice under the mouse; clicking again walks through overlapping ones.
pub fn drawSliceOverview(app: anytype, sl: *const ws.dsp.Slicer, height: f32) void {
    const width = @max(1, zgui.getContentRegionAvail()[0]);
    const origin = zgui.getCursorScreenPos();
    const clicked = zgui.invisibleButton("##slice-overview", .{ .w = width, .h = height });
    const draw_list = zgui.getWindowDrawList();
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + width, origin[1] + height }, .col = style.color(theme.bg0), .rounding = style.panel_rounding });

    var overview: [2048]f32 = @splat(0);
    var bands: [2048]waveform.Band = @splat(.mid);
    const count = @min(@min(sl.samples.len, overview.len), @as(usize, @intFromFloat(width)));
    if (count == 0) return;
    if (sl.slice_count > 0) {
        sliceBuckets(sl, overview[0..count], bands[0..count]);
        updateSliceGlow(app, sl);
    } else {
        waveform.peakBucketsWarped(sl.samples, overview[0..count], 0, 1, 1);
        waveform.bandBuckets(sl.samples, bands[0..count], sl.sample_rate, 0, 1, 1);
    }

    const selected = app.core.slicer_cursor[0];
    if (zgui.isItemHovered(.{}) or clicked) {
        const norm = std.math.clamp((zgui.getMousePos()[0] - origin[0]) / width, 0, 1);
        if (sliceAt(sl.slices[0..sl.slice_count], selected, norm)) |index| {
            zgui.setMouseCursor(.hand);
            if (clicked) app.core.slicer_cursor[0] = @intCast(index);
            if (index != selected) {
                const slice = &sl.slices[index];
                draw_list.addRectFilled(.{
                    .pmin = .{ origin[0] + slice.start_norm * width, origin[1] },
                    .pmax = .{ origin[0] + slice.end_norm * width, origin[1] + height },
                    .col = style.color(.{ theme.audio[0], theme.audio[1], theme.audio[2], 0.18 }),
                });
            }
        }
    }
    if (selected < sl.slice_count) {
        const slice = sl.slices[selected];
        draw_list.addRectFilled(.{
            .pmin = .{ origin[0] + slice.start_norm * width, origin[1] },
            .pmax = .{ origin[0] + slice.end_norm * width, origin[1] + height },
            .col = style.color(.{ theme.focus[0], theme.focus[1], theme.focus[2], 0.14 }),
        });
    }
    const mid_y = origin[1] + height / 2;
    const column_w = width / @as(f32, @floatFromInt(count));
    var wave = plot.Wave.begin(draw_list, mid_y);
    for (overview[0..count], 0..) |peak, i| {
        const norm = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count));
        const column = sliceColumn(app, sl, norm, bands[i]) orelse SliceColumn{ .gain = 1, .color = bandColor(bands[i]) };
        wave.column(origin[0] + norm * width, column_w, @max(1, peak * column.gain * height / 2 * 0.94), column.color);
    }
    drawSliceBoundaries(sl, selected, draw_list, origin, width, height, false);
}

fn drawSliceBoundaries(slicer: *const ws.dsp.Slicer, selected: usize, draw_list: zgui.DrawList, origin: [2]f32, width: f32, height: f32, editing: bool) void {
    const slices = slicer.slices[0..slicer.slice_count];
    // The top edge in the editor also carries the fade handles.
    const label_y = origin[1] + (if (editing) 8 + plot.handle_r + 4 else @as(f32, 4));
    for (slices, 0..) |*slice, index| {
        const x = origin[0] + slice.start_norm * width;
        const current = index == selected;
        draw_list.addLine(.{
            .p1 = .{ x, origin[1] },
            .p2 = .{ x, origin[1] + height },
            .col = style.color(if (current) theme.focus else .{ theme.fg2[0], theme.fg2[1], theme.fg2[2], 0.42 }),
            .thickness = if (current) 2 else 1,
        });
        var buf: [3]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "{d}", .{index + 1}) catch unreachable;
        const size = zgui.calcTextSize(label, .{});
        if (!sliceLabelFits(slices, index, selected, width, size[0])) continue;
        draw_list.addRectFilled(.{
            .pmin = .{ x + 2, label_y },
            .pmax = .{ x + 6 + size[0], label_y + size[1] },
            .col = style.color(theme.bg0),
        });
        draw_list.addText(.{ x + 4, label_y }, style.color(if (current) theme.focus else theme.fg2), "{s}", .{label});
    }
}

fn sliceLabelFits(slices: []const ws.dsp.Pad, index: usize, selected: usize, width: f32, label_w: f32) bool {
    const start = slices[index].start_norm;
    const needed = @max(28, label_w + 8);
    if ((slices[index].end_norm - start) * width < needed) return false;
    // Cuts can overlap or be out of order. Coincident starts share one label,
    // with the current slice taking priority.
    for (slices, 0..) |*other, i| {
        if (i == index) continue;
        const dx = (other.start_norm - start) * width;
        if (dx > 0 and dx < needed) return false;
        if (dx == 0 and (i == selected or (index != selected and i < index))) return false;
    }
    return true;
}

test "slice boundary labels fit uneven, overlapping and coincident cuts" {
    const slices = [_]ws.dsp.Pad{
        .{ .samples = &.{}, .start_norm = 0 },
        .{ .samples = &.{}, .start_norm = 0.99 },
        .{ .samples = &.{}, .start_norm = 0.02, .end_norm = 0.06 },
        .{ .samples = &.{}, .start_norm = 0.02 },
    };
    try std.testing.expect(!sliceLabelFits(&slices, 0, 0, 800, 8));
    try std.testing.expect(!sliceLabelFits(&slices, 1, 0, 800, 16));
    try std.testing.expect(sliceLabelFits(&slices, 2, 0, 800, 16));
    try std.testing.expect(!sliceLabelFits(&slices, 2, 0, 800, 28));
    try std.testing.expect(!sliceLabelFits(&slices, 2, 3, 800, 16));
    try std.testing.expect(sliceLabelFits(&slices, 3, 3, 800, 16));
}

fn drawRegionHandle(draw_list: zgui.DrawList, x: f32, top: f32, height: f32, accent: [4]f32, active: bool) void {
    const line_color = if (active) accent else [4]f32{ accent[0], accent[1], accent[2], 0.7 };
    draw_list.addLine(.{ .p1 = .{ x, top }, .p2 = .{ x, top + height }, .col = style.color(line_color), .thickness = if (active) 2 else 1.5 });
    // At the foot: the fade handles own the top edge.
    plot.handle(draw_list, .{ x, top + height - plot.handle_r - 4 }, accent, active);
}

fn drawFadeLine(draw_list: zgui.DrawList, silent_x: f32, full_x: f32, top: f32, mid_y: f32, accent: [4]f32, active: bool, curve: f32) void {
    const full_y = top + 8;
    const line_color = if (active) accent else [4]f32{ accent[0], accent[1], accent[2], 0.85 };
    var previous = [2]f32{ silent_x, mid_y };
    for (1..17) |step| {
        const t = @as(f32, @floatFromInt(step)) / 16.0;
        const shaped = ws.dsp.synth_math.bendShape(t, curve);
        const next = [2]f32{ silent_x + (full_x - silent_x) * t, mid_y + (full_y - mid_y) * shaped };
        draw_list.addLine(.{ .p1 = previous, .p2 = next, .col = style.color(line_color), .thickness = if (active) 2 else 1.5 });
        previous = next;
    }
    plot.handle(draw_list, .{ full_x, full_y }, accent, active);
}
