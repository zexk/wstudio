//! Synth editor parameter sections drawn as a grid of module
//! cards - each card a display (waveform, LFO shape, envelope)
//! over a wrapped grid of knob and stepper cells, laid out band by band
//! from synth_layout's placements.

const std = @import("std");
const ws = @import("wstudio");
const synth_ed = @import("../../ui/editors/synth.zig");
const synth_layout = @import("../../ui/synth_layout.zig");
const gui_style = @import("../style.zig");
const widgets = @import("../widgets.zig");
const scroll = @import("../scroll.zig");
const plot = @import("../plot.zig");
const zgui = @import("zgui");

const color = gui_style.color;
const theme = &gui_style.palette;

pub fn draw(app: anytype) void {
    const track = app.core.synth_track;
    if (track >= app.core.session.racks.items.len) return;
    const synth = switch (app.core.session.racks.items[track].instrument) {
        .poly_synth => |*s| s,
        else => {
            zgui.textDisabled("Select a synth track", .{});
            return;
        },
    };
    switch (app.core.synth_subview) {
        .main => drawMain(app, synth),
        .mod => drawSections(app, synth, &synth_layout.mod_sections, synth_layout.modPlacements, "synth-mod"),
    }
}

/// The sections making up one tab group, read off the layout table - the
/// index runs (1..4, 6..9, ...) used to be spelled out at every call site
/// and had to be re-checked by hand whenever a card moved.
fn tabGroup(g: synth_layout.TabGroup) []const synth_layout.SectionDef {
    for (synth_layout.main_sections, 0..) |sec, i| {
        if (sec.tab_group != g) continue;
        const range = synth_layout.tabGroupRange(&synth_layout.main_sections, i).?;
        return synth_layout.main_sections[range.start..range.end];
    }
    unreachable;
}

/// Which card that group is showing. Shared with the TUI (App holds the
/// state), so the two frontends open on the same tab.
fn tabState(app: anytype, g: synth_layout.TabGroup) *u8 {
    return switch (g) {
        .osc => &app.core.synth_osc_tab,
        .lfo => &app.core.synth_lfo_tab,
        .filter => &app.core.synth_filter_tab,
        .env => &app.core.synth_env_tab,
        .none => unreachable,
    };
}

/// Stable ImGui child id per group.
fn tabChildId(g: synth_layout.TabGroup) [:0]const u8 {
    return switch (g) {
        .osc => "synth-osc-tabs",
        .lfo => "synth-lfo-tabs",
        .filter => "synth-filter-tabs",
        .env => "synth-env-tabs",
        .none => unreachable,
    };
}

/// The main page's panels, row by row: the sound path, then modulation,
/// then playing. A `cells` panel is as wide as that many knob cells; the
/// row's `flex` panels share whatever width is left, by weight.
const Panel = struct {
    what: union(enum) { card: usize, tabs: synth_layout.TabGroup },
    cells: f32 = 0,
    flex: f32 = 0,
};

// zig fmt: off
const main_rows = [_][]const Panel{
    &.{ .{ .what = .{ .tabs = .osc }, .flex = 1 }, .{ .what = .{ .card = 4 }, .cells = 2 }, .{ .what = .{ .card = 5 }, .cells = 2 }, .{ .what = .{ .tabs = .filter }, .cells = 4 } },
    &.{ .{ .what = .{ .tabs = .env }, .flex = 5 }, .{ .what = .{ .tabs = .lfo }, .flex = 7 } },
    &.{ .{ .what = .{ .card = 0 }, .cells = 4 }, .{ .what = .{ .card = 14 }, .cells = 2 }, .{ .what = .{ .card = 15 }, .flex = 1 }, .{ .what = .{ .card = 16 }, .cells = 1 } },
};
// zig fmt: on

/// Each row's height from the last frame: the tallest panel's content.
/// Every panel in the row is drawn that tall, so a row ends on one line.
var row_heights: [main_rows.len]f32 = @splat(0);

/// Height each graph row gains over its floor, out of the room the rows left
/// under them last frame, so a tall window grows the plots instead of a blank
/// strip under the panels. Derived from the rows' floor rather than their
/// last total, or the graphs and the gap they fill would chase each other.
var graph_grow: f32 = 0;
/// The oscillator row and the envelope/LFO row. Their tallest panel holds a
/// graph, so each grows by exactly `graph_grow`.
const graph_rows = 2;
const max_graph_grow: f32 = 160;

fn drawMain(app: anytype, synth: *ws.dsp.PolySynth) void {
    const available = zgui.getContentRegionAvail();
    if (available[0] < 1080 or app.core.synth_section_focus) {
        graph_grow = 0;
        drawSections(app, synth, &synth_layout.main_sections, synth_layout.mainPlacements, "synth-main");
        return;
    }

    synth_ed.syncTabsToCursor(&app.core);
    app.core.last_cols = 160;

    const gap: f32 = 10;
    const body = zgui.getCursorPos();
    var known_h: f32 = 0;
    for (row_heights) |h| known_h += h;

    if (known_h > 0) {
        const total = known_h + gap * @as(f32, @floatFromInt(main_rows.len - 1));
        const floor_total = total - graph_rows * graph_grow;
        // Whole pixels: ImGui rounds item positions, so a fractional share
        // never lands back on the same total and the rows jitter.
        graph_grow = @floor(std.math.clamp((available[1] - floor_total - gui_style.space_sm) / graph_rows, 0, max_graph_grow));
    }

    const width = available[0];
    var y = body[1];
    for (main_rows, 0..) |row, r| {
        var fixed: f32 = 0;
        var weight: f32 = 0;
        for (row) |panel| {
            fixed += if (panel.cells > 0) widgets.cardWidth(panel.cells) else 0;
            weight += panel.flex;
        }
        const spare = @max(0, width - fixed - gap * @as(f32, @floatFromInt(row.len - 1)));
        var x = body[0];
        var tallest: f32 = 0;
        for (row) |panel| {
            const w = if (panel.cells > 0) widgets.cardWidth(panel.cells) else spare * panel.flex / weight;
            zgui.setCursorPos(.{ x, y });
            tallest = @max(tallest, drawPanel(app, synth, panel, w, row_heights[r]));
            x += w + gap;
        }
        row_heights[r] = tallest;
        y += @max(tallest, row_heights[r]) + gap;
    }
    zgui.setCursorPos(.{ body[0], y - gap });
    zgui.dummy(.{ .w = 0, .h = 0 });
}

/// Draws one panel `height` tall (0 sizes it to its content) and returns the
/// height its content needs.
fn drawPanel(app: anytype, synth: *ws.dsp.PolySynth, panel: Panel, width: f32, height: f32) f32 {
    var content_h: f32 = 0;
    switch (panel.what) {
        .card => |index| drawCardSized(app, synth, synth_layout.main_sections[index], "synth-main", index, width, height, &content_h),
        .tabs => |group| drawTabbedCardSized(app, synth, group, width, height, &content_h),
    }
    return content_h;
}

fn drawSections(
    app: anytype,
    synth: *ws.dsp.PolySynth,
    comptime sections: []const synth_layout.SectionDef,
    comptime placementsFor: fn (usize) []const synth_layout.Placement,
    comptime child_prefix: []const u8,
) void {
    const gap: f32 = 12;
    const available_width = zgui.getContentRegionAvail()[0];
    const width_columns: usize = if (available_width >= 1500) 4 else if (available_width >= 1080) 3 else if (available_width >= 650) 2 else 1;
    const columns = @min(width_columns, sections.len);
    // Keeps j/k/{/}/g/G in sync with the column grid actually on screen -
    // synth_layout.numCols buckets the same way from a terminal-width
    // number, so this just maps GUI's own column count onto that bucketing
    // (see App.last_cols's doc comment: it's read back by handleKey, not
    // fed a parameter, so it has to be kept current here every frame).
    app.core.last_cols = if (columns == 4) 210 else if (columns == 3) 160 else if (columns == 2) 108 else 80;
    const placements = placementsFor(columns);
    const column_w = @max(280, (available_width - gap * @as(f32, @floatFromInt(columns - 1))) / @as(f32, @floatFromInt(columns)));
    synth_ed.syncTabsToCursor(&app.core);

    // `z` isolates the cursor's section. The TUI has drawn only that card
    // since the key shipped; the GUI ignored the flag entirely, so `z` there
    // toggled a state with no visible effect whatsoever.
    if (app.core.synth_section_focus) {
        if (cursorSection(sections, app.core.synth_cursor)) |index| {
            if (sections[index].tab_group != .none)
                drawTabbedCard(app, synth, sections[index].tab_group, 0)
            else
                drawCard(app, synth, sections[index], child_prefix, index, 0);
            return;
        }
    }

    for (0..columns) |col| {
        if (col > 0) zgui.sameLine(.{ .spacing = gap });
        zgui.beginGroup();
        for (sections, placements, 0..) |section, placement, index| {
            // A tab group draws one card, at its first member's slot.
            if (synth_layout.tabGroupRange(sections, index)) |range| {
                if (index != range.start) continue;
                if (placement.col == col) drawTabbedCard(app, synth, section.tab_group, column_w);
                continue;
            }
            if (placement.col == col) drawCard(app, synth, section, child_prefix, index, column_w);
        }
        zgui.endGroup();
    }
}

fn drawTabbedCard(app: anytype, synth: *ws.dsp.PolySynth, g: synth_layout.TabGroup, width: f32) void {
    drawTabbedCardSized(app, synth, g, width, 0, null);
}

fn drawTabbedCardSized(app: anytype, synth: *ws.dsp.PolySynth, g: synth_layout.TabGroup, width: f32, height: f32, content_h: ?*f32) void {
    const sections = tabGroup(g);
    const tab = tabState(app, g);
    const child_id = tabChildId(g);
    tab.* = @min(tab.*, @as(u8, @intCast(sections.len - 1)));
    const slot = tab.*;
    const section = sections[slot];
    scroll.noteFocusRow(synth_layout.sectionHasParam(section, app.core.synth_cursor), zgui.getCursorScreenPos()[1], 0);
    if (widgets.beginCard(child_id, width, height)) {
        for (sections, 0..) |tab_section, i| {
            if (i > 0) zgui.sameLine(.{ .spacing = 5 });
            const active = i == slot;
            var label_buf: [48]u8 = undefined;
            const off = !active and synth_layout.sectionOff(tab_section, synth);
            const label = std.fmt.bufPrintZ(&label_buf, "{s}{s}##{s}-{d}", .{ tab_section.title, if (off) " off" else "", child_id, i }) catch continue;
            if (widgets.choiceButton(label, active, theme.focus, .{ .idle_ink = if (off) theme.fg3 else null })) {
                tab.* = @intCast(i);
                app.core.synth_cursor = tab_section.params[0].id;
            }
        }
        if (synth_layout.sectionGate(section)) |id| {
            const header_w = zgui.getContentRegionAvail()[0];
            const tabs_w = zgui.getItemRectMax()[0] - zgui.getCursorScreenPos()[0];
            const gate_w = widgets.knobCellW();
            if (gateSpacing(header_w, tabs_w, gate_w)) |gap| zgui.sameLine(.{ .spacing = gap });
            const on = !synth_layout.sectionOff(section, synth);
            if (widgets.segmentedBox("##synth-tab-gate", &.{ "off", "on" }, @intFromBool(on), theme.focus, app.core.synth_cursor == id, gate_w, 0) != null)
                nudgeParam(app, id, 'h');
        }
        drawSectionBody(app, synth, section);
        if (content_h) |h| h.* = widgets.cardContentHeight();
    }
    widgets.endCard();
}

/// Keep the switch on its own line when the tabs need the full header.
fn gateSpacing(available: f32, tabs_w: f32, gate_w: f32) ?f32 {
    const gap = available - tabs_w - gate_w;
    return if (gap >= gui_style.space_sm) gap else null;
}

test "synth tab gates fit beside the tabs or wrap clear of them" {
    try std.testing.expectEqual(@as(?f32, 144), gateSpacing(424, 192, 88));
    try std.testing.expectEqual(@as(?f32, gui_style.space_sm), gateSpacing(288, 192, 88));
    try std.testing.expectEqual(@as(?f32, null), gateSpacing(287, 192, 88));
}

test "synth tab switches edit the enabled parameter of the displayed module" {
    var app: @import("../app.zig").App = .{ .core = try @import("../../ui/app.zig").App.init(std.testing.allocator, std.testing.io) };
    defer app.deinit();
    try app.core.session.setInstrument(0, .poly_synth);
    app.core.openTrack(0);
    const synth = &app.core.session.racks.items[0].instrument.poly_synth;
    var block: [64]ws.types.Sample = undefined;
    app.core.session.engine.process(&block);
    for ([_]u16{ 6, 50, 45 }) |id| {
        const section = synth_layout.mainSectionOf(id).?.*;
        const was_off = synth_layout.sectionOff(section, synth);
        nudgeParam(&app, synth_layout.sectionGate(section).?, 'h');
        app.core.session.engine.process(&block);
        try std.testing.expectEqual(id, app.core.synth_cursor);
        try std.testing.expectEqual(!was_off, synth_layout.sectionOff(section, synth));
    }
}

/// Which section owns `cursor`, for `z`'s isolate-one-card mode.
fn cursorSection(sections: []const synth_layout.SectionDef, cursor: u16) ?usize {
    for (sections, 0..) |section, index| {
        if (synth_layout.sectionHasParam(section, cursor)) return index;
    }
    return null;
}

fn drawCard(
    app: anytype,
    synth: *ws.dsp.PolySynth,
    section: synth_layout.SectionDef,
    comptime child_prefix: []const u8,
    index: usize,
    width: f32,
) void {
    drawCardSized(app, synth, section, child_prefix, index, width, 0, null);
}

fn drawCardSized(
    app: anytype,
    synth: *ws.dsp.PolySynth,
    section: synth_layout.SectionDef,
    comptime child_prefix: []const u8,
    index: usize,
    width: f32,
    height: f32,
    content_h: ?*f32,
) void {
    var child_buf: [48]u8 = undefined;
    const child_id = std.fmt.bufPrintZ(&child_buf, "{s}-{d}", .{ child_prefix, index }) catch return;
    // A card whose child lies entirely outside the scroll viewport is
    // skipped wholesale: `beginChild` returns false and nothing inside it
    // runs, the focused param's own `noteFocusRow` included - which is
    // exactly the case cursor-following exists for. Mark the card itself
    // first so `j` past the fold still has somewhere to scroll to; a card
    // that does draw overwrites this with its focused row's real band.
    scroll.noteFocusRow(synth_layout.sectionHasParam(section, app.core.synth_cursor), zgui.getCursorScreenPos()[1], 0);
    if (widgets.beginCard(child_id, width, height)) {
        drawSectionCard(app, synth, section);
        if (content_h) |h| h.* = widgets.cardContentHeight();
    }
    widgets.endCard();
}

fn drawSectionCard(app: anytype, synth: *ws.dsp.PolySynth, section: synth_layout.SectionDef) void {
    const accent = instrument_accent.*;
    const gate = synth_layout.sectionGate(section);
    if (gate) |id| {
        var gate_buf: [32]u8 = undefined;
        const gate_id = std.fmt.bufPrintZ(&gate_buf, "synth-gate-{d}", .{id}) catch "synth-gate";
        const on = (synth.paramValue(id) orelse 0) >= 0.5;
        if (widgets.sectionTitleGate(section.title, accent, .{ .id = gate_id, .on = on, .focused = app.core.synth_cursor == id })) {
            nudgeParam(app, id, 'h');
        }
    } else {
        widgets.sectionTitle(section.title, accent);
    }

    drawSectionBody(app, synth, section);
}

fn drawSectionBody(app: anytype, synth: *ws.dsp.PolySynth, section: synth_layout.SectionDef) void {
    // One accent for every control, so the page reads as one instrument;
    // a section's own colour stays on its display (wave, curve).
    const accent = instrument_accent.*;
    const tone = sectionColor(section.tone);
    const gate = synth_layout.sectionGate(section);
    // A gated-off module still shows its settings, greyed - the same
    // "these are here but doing nothing" cue the TUI's dimmed rows give.
    const gated_off = synth_layout.sectionOff(section, synth);
    if (gated_off) zgui.pushStyleVar1f(.{ .idx = .alpha, .v = 0.45 });
    defer if (gated_off) zgui.popStyleVar(.{});

    for (section.params) |entry| {
        if (isOscPositionParam(entry.id)) drawOscDisplay(synth, entry.id, tone);
        if (lfoShapeSlot(entry.id)) |slot| {
            drawLfoDisplay(synth, slot, tone);
            drawLfoCustomCurve(app, synth, slot);
        }
    }

    var cells: usize = 0;
    for (section.params) |entry| {
        if (gate != null and entry.id == gate.?) continue;
        if (entry.fields == 3 or isMatrixPolarity(entry.id)) continue;
        cells += 1;
    }
    var flow = widgets.Flow.init(cells);
    for (section.params) |entry| {
        if (gate != null and entry.id == gate.?) continue;
        // A mod-matrix slot: source, dest and depth are one row, not three.
        if (entry.fields == 3) {
            flow.brk();
            drawMatrixRow(app, synth, entry.id, accent);
            continue;
        }
        // Polarity toggles are drawn as the last cell of their own matrix
        // row above, not as a standalone param.
        if (isMatrixPolarity(entry.id)) continue;
        // The ADSR plot is the visual cue and mouse surface above the params
        // it covers. Those params still get their own knob cells.
        if (isEnvelopeBase(entry.id)) {
            flow.brk();
            drawEnvelope(app, synth, entry.id);
            flow.brk();
        }
        var label_buf: [48]u8 = undefined;
        drawParam(app, synth, entry.id, synth_ed.paramLabelFor(synth, entry.id, &label_buf), accent, &flow);
    }
}

// ENV 1 (16-19), ENV 2 (24-27), and ENV 3 (122-125) each pack
// attack/decay/sustain/release at base_id+0..3 - see synth_layout.zig's
// comment on why engine param ids never move. That fixed layout is what
// lets one drawEnvelope cover all three instead of three near-identical
// knob rows.
fn isEnvelopeBase(id: u16) bool {
    return id == 16 or id == 24 or id == 122;
}

fn isMatrixPolarity(id: u16) bool {
    const base = ws.dsp.PolySynth.mod_unipolar_id_base;
    return id >= base and id < base + ws.dsp.PolySynth.max_mod_rows;
}

fn sendParam(app: anytype, id: u16, value: f32) void {
    app.recordSynthEdit();
    _ = app.core.session.engine.setTrackParam(app.core.synth_track, id, value);
    app.core.dirty = true;
}

fn drawEnvelope(app: anytype, synth: *ws.dsp.PolySynth, base_id: u16) void {
    var attack = synth.paramValue(base_id) orelse return;
    var decay = synth.paramValue(base_id + 1) orelse return;
    var sustain = synth.paramValue(base_id + 2) orelse return;
    var release = synth.paramValue(base_id + 3) orelse return;
    const curve_ids: [3]u16 = switch (base_id) {
        16 => .{ 246, 400, 401 },
        24 => .{ 247, 402, 403 },
        else => .{ 248, 404, 405 },
    };
    var curves = [3]f32{
        synth.paramValue(curve_ids[0]) orelse return,
        synth.paramValue(curve_ids[1]) orelse return,
        synth.paramValue(curve_ids[2]) orelse return,
    };
    const a_range = (ws.dsp.PolySynth.findAutomatableParam(base_id) orelse return).range;
    const d_range = (ws.dsp.PolySynth.findAutomatableParam(base_id + 1) orelse return).range;
    const r_range = (ws.dsp.PolySynth.findAutomatableParam(base_id + 3) orelse return).range;

    var label_buf: [32]u8 = undefined;
    const label = std.fmt.bufPrintZ(&label_buf, "adsr##gui-synth-{d}", .{base_id}) catch return;
    const cursor = app.core.synth_cursor;
    const focused_stage: ?u2 = if (cursor >= base_id and cursor <= base_id + 3) @intCast(cursor - base_id) else null;

    const result = widgets.adsrEditor(label, .{
        .attack = &attack,
        .decay = &decay,
        .sustain = &sustain,
        .release = &release,
        .attack_range = a_range,
        .decay_range = d_range,
        .release_range = r_range,
        .curves = .{ &curves[0], &curves[1], &curves[2] },
        .accent = theme.rhythm,
        .focused_stage = focused_stage,
        .height = 90 + graph_grow,
        .live = envLive(synth, switch (base_id) {
            16 => 0,
            24 => 1,
            else => 2,
        }),
    });
    if (result.changed[0]) sendParam(app, base_id, attack);
    if (result.changed[1]) sendParam(app, base_id + 1, decay);
    if (result.changed[2]) sendParam(app, base_id + 2, sustain);
    if (result.changed[3]) sendParam(app, base_id + 3, release);
    for (result.curve_changed, curve_ids, curves) |changed, id, curve| if (changed) sendParam(app, id, curve);
    if (result.activated_stage) |stage| app.core.synth_cursor = switch (stage) {
        0 => base_id,
        1 => base_id + 1,
        2 => base_id + 2,
        else => base_id + 3,
    };
}

/// Which drawn-LFO slot (0/1/2) a MOD section's "shape" entry drives -
/// see `dsp.synth.lfo_custom_id_base`'s id-layout doc comment. `null` for
/// every other id (rate, matrix rows, ...), so the extra draw call below is
/// a no-op for them.
fn lfoShapeSlot(id: u16) ?usize {
    return switch (id) {
        28 => 0,
        95 => 1,
        97 => 2,
        else => null,
    };
}

/// The drawn LFO shape's breakpoint editor - drawn right under that LFO's
/// shape/rate rows, only while the shape is actually set to `.drawn`
/// (picking any other shape via the +/- cycle above just hides it again).
/// Reuses widgets.curveEditor exactly like the automation view does (see
/// that view's own drawCurve for the fuller-chrome version); this one skips
/// the bar-ruler/axis-label chrome since a single LFO cycle doesn't need
/// them, just the plot.
fn drawLfoCustomCurve(app: anytype, synth: *ws.dsp.PolySynth, slot: usize) void {
    const shape = switch (slot) {
        0 => synth.lfo_shape,
        1 => synth.lfo2_shape,
        else => synth.lfo3_shape,
    };
    if (shape != .drawn) return;

    const count = synth.lfo_custom_count[slot];
    var curve_buf: [ws.dsp.synth.max_lfo_shape_points]widgets.CurvePoint = undefined;
    var bend_buf: [ws.dsp.synth.max_lfo_shape_points]f32 = undefined;
    for (synth.lfo_custom[slot][0..count], curve_buf[0..count], bend_buf[0..count]) |src, *dst, *bend| {
        dst.* = .{ .beat = src.phase, .value = src.value };
        bend.* = src.curve;
    }

    var label_buf: [32]u8 = undefined;
    const label = std.fmt.bufPrintZ(&label_buf, "lfo-custom##gui-synth-{d}", .{slot}) catch return;
    const base: u16 = ws.dsp.synth.lfo_custom_id_base + @as(u16, @intCast(slot)) * ws.dsp.synth.lfo_custom_ids_per_slot;
    const base_usize: usize = base;
    const count_id: u16 = base + ws.dsp.synth.max_lfo_shape_points * 2;
    const bend_base: u16 = ws.dsp.synth.lfo_curve_id_base + @as(u16, @intCast(slot)) * ws.dsp.synth.max_lfo_shape_points;
    // A cursor parked on a point's bend focuses that same point, so stepping
    // phase -> value -> bend keeps the ring (and the bend knob below) on it.
    const focused_index: ?usize = if (app.core.synth_cursor >= base and app.core.synth_cursor < count_id)
        (app.core.synth_cursor - base) / 2
    else if (app.core.synth_cursor >= bend_base and app.core.synth_cursor < bend_base + ws.dsp.synth.max_lfo_shape_points)
        app.core.synth_cursor - bend_base
    else
        null;

    const result = widgets.curveEditor(label, .{
        .points = curve_buf[0..count],
        .bends = bend_buf[0..count],
        .beat_hi = 1.0,
        .value_lo = -1.0,
        .value_hi = 1.0,
        .snap_beats = 0,
        .grid_divisions = 4,
        .fill = true,
        .accent = theme.modulation,
        .focused_index = focused_index,
        .x_unit_label = "phase",
        .height = lfo_plot_h + graph_grow,
        .live = lfoLive(synth, slot),
    });
    zgui.dummy(.{ .w = 0, .h = gui_style.space_xs });

    // The plot's drag axes are phase and value, so the focused point's
    // segment bend needs a control of its own to be reachable with a mouse.
    if (focused_index) |i| {
        if (i + 1 < count) {
            const bend_id: u16 = @intCast(bend_base + i);
            var bend = synth.lfo_custom[slot][i].curve;
            var id_buf: [40]u8 = undefined;
            const widget_id = std.fmt.bufPrintZ(&id_buf, "##gui-lfo-bend-{d}", .{slot}) catch return;
            var value_buf: [24]u8 = undefined;
            const value_text = std.fmt.bufPrint(&value_buf, "{d:.2}", .{bend}) catch "";
            const bend_result = widgets.knobCell("bend", widget_id, value_text, .{
                .v = &bend,
                .min = -1.0,
                .max = 1.0,
                .cfmt = "%.2f",
                .accent = theme.modulation,
                .focused = app.core.synth_cursor == bend_id,
            });
            if (bend_result.changed) sendParam(app, bend_id, bend);
            if (bend_result.activated) app.core.synth_cursor = bend_id;
        }
    }

    if (result.moved) |m| {
        const phase_id: u16 = @intCast(base_usize + m.index * 2);
        sendParam(app, phase_id, @floatCast(m.beat));
        sendParam(app, phase_id + 1, m.value);
    }
    if (result.inserted) |ins| {
        if (count < ws.dsp.synth.max_lfo_shape_points) {
            var k: usize = 0;
            while (k < count and curve_buf[k].beat < ins.beat) : (k += 1) {}
            var i: usize = count;
            while (i > k) : (i -= 1) {
                const src = curve_buf[i - 1];
                const dst_phase_id: u16 = @intCast(base_usize + i * 2);
                sendParam(app, dst_phase_id, @floatCast(src.beat));
                sendParam(app, dst_phase_id + 1, src.value);
                sendParam(app, @intCast(bend_base + i), bend_buf[i - 1]);
            }
            const new_phase_id: u16 = @intCast(base_usize + k * 2);
            sendParam(app, new_phase_id, @floatCast(ins.beat));
            sendParam(app, new_phase_id + 1, ins.value);
            // A point dropped into a bent segment splits it; both halves
            // keeping the old bend is closer to the drawn shape than
            // straightening either one.
            sendParam(app, @intCast(bend_base + k), if (k > 0) bend_buf[k - 1] else 0);
            sendParam(app, count_id, @floatFromInt(count + 1));
            app.core.synth_cursor = new_phase_id;
        }
    }
    if (result.removed) |beat| {
        var idx: ?usize = null;
        for (curve_buf[0..count], 0..) |p, i| {
            if (@abs(p.beat - beat) < 1e-6) {
                idx = i;
                break;
            }
        }
        if (idx) |ix| {
            var i: usize = ix;
            while (i + 1 < count) : (i += 1) {
                const src = curve_buf[i + 1];
                const dst_phase_id: u16 = @intCast(base_usize + i * 2);
                sendParam(app, dst_phase_id, @floatCast(src.beat));
                sendParam(app, dst_phase_id + 1, src.value);
                sendParam(app, @intCast(bend_base + i), bend_buf[i + 1]);
            }
            sendParam(app, count_id, @floatFromInt(count - 1));
        }
    }
    if (result.activated_index) |i| app.core.synth_cursor = @intCast(base_usize + i * 2);
}

/// The section's palette slot, from what it does to the signal rather than
/// from where it happens to sit in the table (this hashed the section
/// *index* into an accent before, so the same card changed color whenever a
/// section was added ahead of it, and two oscillators could land on two
/// different colors).
const instrument_accent = &theme.focus;

fn sectionColor(tone: synth_layout.Tone) [4]f32 {
    return switch (tone) {
        .source => theme.focus,
        .filter => theme.audio,
        .env => theme.rhythm,
        .mod => theme.modulation,
        .util => theme.fg2,
    };
}

const depth_diameter: f32 = 20;

/// Keep the polarity column fixed even when an unused slot says "off"
/// instead of showing a signed depth.
fn matrixDepthLayout(depth_x: f32, row_y: f32, unit: f32, value_w: f32) struct { dial_y: f32, text_x: f32, polarity_x: f32 } {
    const text_x = depth_x + depth_diameter + 6;
    return .{
        .dial_y = row_y + @floor((unit + 8 - depth_diameter) / 2),
        .text_x = text_x,
        .polarity_x = text_x + value_w + gui_style.space_sm,
    };
}

test "synth matrix centres the dial and reserves a full signed depth before polarity" {
    const row = matrixDepthLayout(417, 141, 17, 36);
    try std.testing.expectEqual(143, row.dial_y);
    try std.testing.expectEqual(443, row.text_x);
    try std.testing.expectEqual(487, row.polarity_x);
    const large = matrixDepthLayout(610, 200, 24, 50);
    try std.testing.expectEqual(206, large.dial_y);
    try std.testing.expectEqual(50 + gui_style.space_sm, large.polarity_x - large.text_x);
}

/// One mod-matrix slot per line, with all controls centred on the steppers.
fn drawMatrixRow(app: anytype, synth: *ws.dsp.PolySynth, base_id: u16, accent: [4]f32) void {
    const slot = (ws.dsp.PolySynth.matrixParamAddr(base_id) orelse return).row;
    if (slot >= synth.mod_matrix.len) return;
    const row = synth.mod_matrix[slot];
    const on = row.source != .none;
    const unit = zgui.getFontSize();
    const start = zgui.getCursorPos();
    const src_x = start[0] + unit * 1.7;
    const dest_x = src_x + unit * 8.6;
    const depth_x = dest_x + unit * 12.4;
    const value_w = @max(zgui.calcTextSize("+0.00", .{})[0], zgui.calcTextSize("-0.00", .{})[0], zgui.calcTextSize("off", .{})[0]);
    const layout = matrixDepthLayout(depth_x, start[1], unit, value_w);

    zgui.beginGroup();
    defer zgui.endGroup();
    zgui.alignTextToFramePadding();
    zgui.textColored(if (on) theme.fg2 else theme.fg3, "{d}", .{slot + 1});
    zgui.setCursorPos(.{ src_x, start[1] });
    drawSlotStepper(app, base_id, synth_layout.modSourceName(row.source), unit * 7.6, accent);
    zgui.setCursorPos(.{ dest_x, start[1] });
    var target_buf: [80]u8 = undefined;
    const rack = app.core.session.racks.items[app.core.synth_track];
    drawSlotStepper(app, base_id + 1, synth_ed.modTargetLabel(rack, row, &target_buf), unit * 11.4, accent);
    zgui.setCursorPos(.{ depth_x, layout.dial_y });

    const depth_id = base_id + 2;
    const param = ws.dsp.PolySynth.findAutomatableParam(depth_id) orelse return;
    var depth = row.depth;
    var id_buf: [32]u8 = undefined;
    const widget_id = std.fmt.bufPrintZ(&id_buf, "##synth-depth-{d}", .{depth_id}) catch return;
    const result = widgets.knob(widget_id, .{
        .v = &depth,
        .min = param.range[0],
        .max = param.range[1],
        .cfmt = "%.2f",
        .accent = if (on) accent else theme.fg3,
        .focused = app.core.synth_cursor == depth_id,
        .diameter = depth_diameter,
    });
    if (result.changed) sendParam(app, depth_id, depth);
    if (result.activated) app.core.synth_cursor = depth_id;
    if (result.reset) {
        app.core.synth_cursor = depth_id;
        synth_ed.resetParam(&app.core);
    }
    zgui.setCursorPos(.{ layout.text_x, start[1] });
    zgui.alignTextToFramePadding();
    if (on) {
        const sign: []const u8 = if (row.depth >= 0.0) "+" else "";
        zgui.textColored(theme.fg2, "{s}{d:.2}", .{ sign, row.depth });
    } else {
        zgui.textColored(theme.fg3, "off", .{});
    }

    zgui.setCursorPos(.{ layout.polarity_x, start[1] });
    const pol_id: u16 = @intCast(ws.dsp.PolySynth.mod_unipolar_id_base + slot);
    const focused = app.core.synth_cursor == pol_id;
    const pol_ink = if (focused or (on and row.source.isBipolar())) accent else theme.fg2;
    var pol_buf: [32]u8 = undefined;
    const pol_widget = std.fmt.bufPrintZ(&pol_buf, "##synth-polarity-{d}", .{slot}) catch return;
    zgui.beginGroup();
    const picked = widgets.segmentedBox(pol_widget, &.{ "bipolar", "unipolar" }, @intFromBool(row.unipolar), pol_ink, focused, unit * 7.6, 0);
    zgui.endGroup();
    if (picked) |choice| {
        nudgeParam(app, pol_id, if (choice == 0) 'h' else 'l');
    } else wheelSwitch(app, pol_id, 0);
}

/// A matrix slot's source or destination: the same boxed stepper the param
/// grid uses, at an explicit width so the column lines up however wide the
/// names in it happen to render, and with no caption (the slot number and
/// the column position already say which field this is).
fn drawSlotStepper(app: anytype, id: u16, display: []const u8, width: f32, accent: [4]f32) void {
    var id_buf: [40]u8 = undefined;
    const widget_id = std.fmt.bufPrintZ(&id_buf, "##synth-slot-{d}", .{id}) catch return;
    switch (widgets.stepperCell("", widget_id, display, accent, app.core.synth_cursor == id, width)) {
        -1 => nudgeParam(app, id, 'h'),
        1 => nudgeParam(app, id, 'l'),
        else => {},
    }
}

/// Draws whichever control `id` deserves: a knob cell for a continuous
/// quantity (they flow into a grid), an on/off button,
/// or a named stepper for a list-valued param. The value text is always
/// `synth_ed.paramValueText`'s - the same unit-aware string the status line
/// prints, so a filter type reads "ladder" and a cutoff reads "1.20 kHz"
/// rather than a raw float.
fn drawParam(app: anytype, synth: *ws.dsp.PolySynth, id: u16, label_text: []const u8, accent: [4]f32, flow: *widgets.Flow) void {
    const value = synth.paramValue(id) orelse return;
    var value_buf: [40]u8 = undefined;
    const value_text = synth_ed.paramValueText(synth, id, &value_buf);
    const focused = app.core.synth_cursor == id;

    if (ws.dsp.PolySynth.findAutomatableParam(id)) |param| {
        flow.cell();
        var edited = value;
        const curve_id = synth_ed.curveParam(id);
        var curve = if (curve_id) |cid| synth.paramValue(cid) orelse 0 else 0;
        var id_buf: [40]u8 = undefined;
        const widget_id = std.fmt.bufPrintZ(&id_buf, "##gui-synth-{d}", .{id}) catch return;
        const result = widgets.knobCell(label_text, widget_id, value_text, .{
            .v = &edited,
            .modifier_v = if (curve_id != null) &curve else null,
            .min = param.range[0],
            .max = param.range[1],
            .cfmt = "%.3f",
            .accent = accent,
            .focused = focused,
            .logarithmic = logarithmicParam(id),
            .skew = if (zeroSkewParam(id)) 3 else 1,
            .modified = paramModified(app, id, value),
        });
        if (result.changed) sendParam(app, id, edited);
        if (result.modifier_changed) sendParam(app, curve_id.?, curve);
        if (result.activated) app.core.synth_cursor = id;
        if (result.reset) {
            app.core.synth_cursor = id;
            synth_ed.resetParam(&app.core);
        }
        return;
    }

    if (switchNames(id)) |names| {
        var cell = switchFlow(flow.*, zgui.calcTextSize(names[0], .{})[0] + zgui.calcTextSize(names[1], .{})[0]);
        cell.cell();
        flow.used = cell.used;
        var id_buf: [40]u8 = undefined;
        const widget_id = std.fmt.bufPrintZ(&id_buf, "##gui-synth-toggle-{d}", .{id}) catch return;
        const picked = widgets.segmentedCell(label_text, widget_id, &names, @intFromBool(value >= 0.5), accent, focused, cell.cell_w);
        if (picked) |choice| {
            nudgeParam(app, id, if (choice == 0) 'h' else 'l');
        } else if (ws.dsp.PolySynth.isCycleParam(id)) {
            wheelSwitch(app, id, widgets.knob_diameter + widgets.cell_line_gap + zgui.getFontSize());
        }
        return;
    }
    // Everything else is a list-valued param, and it flows in the same grid
    // as the knobs rather than breaking the row for a full-width stepper.
    flow.cell();
    var id_buf: [40]u8 = undefined;
    const widget_id = std.fmt.bufPrintZ(&id_buf, "##gui-synth-step-{d}", .{id}) catch return;
    switch (widgets.stepperCell(label_text, widget_id, value_text, accent, focused, 0)) {
        -1 => nudgeParam(app, id, 'h'),
        1 => nudgeParam(app, id, 'l'),
        else => {},
    }
}

/// Param defaults, read once from a fresh synth: building one per frame
/// would allocate its voices and tables every redraw.
const max_cached_id = 512;
var default_cache: ?[max_cached_id]f32 = null;

fn paramModified(app: anytype, id: u16, value: f32) bool {
    if (id >= max_cached_id) return false;
    if (default_cache == null) {
        var fresh = ws.dsp.PolySynth.init(app.core.allocator, app.core.session.project.sample_rate) catch return false;
        defer fresh.deinit();
        var values: [max_cached_id]f32 = @splat(std.math.nan(f32));
        for (&values, 0..) |*v, i| v.* = fresh.paramValue(@intCast(i)) orelse std.math.nan(f32);
        default_cache = values;
    }
    const default = default_cache.?[id];
    return !std.math.isNan(default) and @abs(value - default) > 1e-4;
}

/// Parameters spanning orders of magnitude need equal knob travel per ratio,
/// not per raw unit. Stored values and automation stay in their plain units.
fn logarithmicParam(id: u16) bool {
    return switch (id) {
        16, 17, 19, 21, 24, 25, 27, 29, 47, 91, 96, 98, 104, 109, 119, 122, 123, 125, 134, 135, 140, 141, 145, 146, 147, 148, 168, 170, 172, 173, 177, 189, 191 => true,
        else => false,
    };
}

/// Zero is a meaningful off/instant value, so true logarithmic mapping cannot
/// represent it. Cubic travel keeps that endpoint and expands useful low time.
fn zeroSkewParam(id: u16) bool {
    return id == 33 or id == 265 or id == 266 or id == 267;
}

fn switchNames(id: u16) ?[2][]const u8 {
    return switch (id) {
        35 => .{ "sine", "sqr" },
        49 => .{ "series", "parallel" },
        else => if (ws.dsp.PolySynth.isToggleParam(id)) .{ "off", "on" } else null,
    };
}

/// Let the two names widen their own slot without changing the knob grid.
fn switchFlow(flow: widgets.Flow, names_w: f32) widgets.Flow {
    var cell = flow;
    cell.cell_w = @max(cell.cell_w, names_w + 2 * gui_style.space_sm);
    cell.slot_w = @max(cell.slot_w, cell.cell_w + widgets.Flow.gap);
    return cell;
}

/// Keep the old stepper's wheel gesture inside the switch, clear of the
/// caption below. Both gestures use the same edit path as h and l.
fn wheelSwitch(app: anytype, id: u16, band: f32) void {
    if (gui_style.wheel_delta == 0 or !zgui.isItemHovered(.{})) return;
    const box_h = zgui.getFontSize() + 8;
    const pad = @max(0, (band - box_h) * 0.5);
    const y = zgui.getMousePos()[1] - zgui.getItemRectMin()[1];
    if (y < pad or y >= pad + box_h) return;
    gui_style.wheel_consumed = true;
    nudgeParam(app, id, if (gui_style.wheel_delta > 0) 'l' else 'h');
}

test "synth switches include two-way enums and give routing both full labels" {
    const grid: widgets.Flow = .{ .cell_w = 88, .slot_w = 94, .avail = 376, .start_x = 0 };
    try std.testing.expectEqualStrings("sqr", switchNames(35).?[1]);
    try std.testing.expectEqualStrings("parallel", switchNames(49).?[1]);
    try std.testing.expectEqualStrings("off", switchNames(121).?[0]);
    try std.testing.expect(switchNames(32) == null);
    try std.testing.expectEqual(grid, switchFlow(grid, 58));
    const wide = switchFlow(grid, 96);
    try std.testing.expectEqual(96 + 2 * gui_style.space_sm, wide.cell_w);
    try std.testing.expectEqual(wide.cell_w + widgets.Flow.gap, wide.slot_w);
}

fn isOscPositionParam(id: u16) bool {
    return id == 185 or id == 186 or id == 187;
}

fn nudgeParam(app: anytype, id: u16, key: u8) void {
    app.core.synth_cursor = id;
    app.core.handleKey(.{ .char = key }, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds);
}

/// The oscillator's own waveform display, at the top of its own card, drawn
/// from that oscillator's table and position. Three cards, three
/// displays, each showing what that oscillator is actually doing - the
/// arrangement Serum, Vital and Massive all use, and what a single sketch
/// in a global header cannot express.
fn drawOscDisplay(synth: *const ws.dsp.PolySynth, position_id: u16, accent: [4]f32) void {
    const shape: struct { wt: ws.dsp.wavetable.Wavetable, wt_pos: f32 } = switch (position_id) {
        185 => .{ .wt = synth.wt, .wt_pos = synth.wt_pos },
        186 => .{ .wt = synth.osc_b_wt, .wt_pos = synth.osc_b_wt_pos },
        else => .{ .wt = synth.osc_c_wt, .wt_pos = synth.osc_c_wt_pos },
    };
    const area = displayWell("##osc-display", 56 + graph_grow);
    const draw_list = zgui.getWindowDrawList();
    plot.vline(draw_list, area, 0.5);
    plot.axis(draw_list, area, 0.5);
    // Two cycles, one point per pixel column, so a bright wavetable frame
    // draws as its own outline instead of an undersampled scribble.
    var trace = plot.Trace.begin(draw_list, accent, area.at(0, 0.5)[1]);
    const columns: usize = @max(2, @as(usize, @intFromFloat(area.w)));
    for (0..columns + 1) |i| {
        const x = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(columns));
        const phase = x * 2;
        const sample = ws.dsp.wavetable.lookup(shape.wt, shape.wt_pos, phase - @floor(phase), 0.0);
        trace.to(area.at(x, 0.5 + 0.5 * std.math.clamp(sample, -1, 1)));
    }
    trace.end();
    zgui.dummy(.{ .w = 0, .h = gui_style.space_xs });
}

/// One cycle of the LFO's shape, at the top of its own card - the LFO
/// counterpart to `drawOscDisplay`, and the same reason Serum gives each
/// LFO a curve panel: "chaos" versus "s&h" is a picture, not a word. Skipped
/// for `.drawn`, which already draws its real breakpoint editor below
/// (see `drawLfoCustomCurve`).
fn drawLfoDisplay(synth: *const ws.dsp.PolySynth, slot: usize, accent: [4]f32) void {
    const shape = switch (slot) {
        0 => synth.lfo_shape,
        1 => synth.lfo2_shape,
        else => synth.lfo3_shape,
    };
    if (shape == .drawn) return;

    const area = displayWell("##lfo-display", lfo_plot_h + graph_grow);
    const draw_list = zgui.getWindowDrawList();
    plot.grid(draw_list, area, 4, 1);
    plot.axis(draw_list, area, 0.5);
    var trace = plot.Trace.begin(draw_list, accent, area.at(0, 0.5)[1]);
    const steps = 192;
    for (0..steps + 1) |i| {
        const phase = @as(f32, @floatFromInt(i)) / @as(f32, steps);
        const sample: f32 = switch (shape) {
            .drawn => 0,
            // Deterministic stand-ins: a real sample-and-hold or chaos run
            // would flicker every frame and read as noise, not as shape.
            .sh => switch (@as(usize, @intFromFloat(phase * 8.0)) % 8) {
                0 => 0.6,
                1 => -0.3,
                2 => 0.9,
                3 => 0.1,
                4 => -0.8,
                5 => 0.4,
                6 => -0.5,
                else => 0.2,
            },
            .chaos => @sin(phase * 11.0) * 0.6 + @sin(phase * 27.0) * 0.35,
        };
        trace.to(area.at(phase, 0.5 + 0.5 * sample));
    }
    trace.end();
    if (lfoLive(synth, slot)) |live| plot.playhead(draw_list, area, area.at(live[0], 0.5 + 0.5 * live[1]), accent);
    zgui.dummy(.{ .w = 0, .h = gui_style.space_xs });
}

/// The LFO graphs' floor height, shared so switching a slot between a drawn
/// shape and a stock one does not move the knobs under it.
const lfo_plot_h: f32 = 88;

/// Reserves a display's row and paints its well; returns where the data
/// goes.
fn displayWell(id: [:0]const u8, height: f32) plot.Rect {
    const width = zgui.getContentRegionAvail()[0];
    const origin = zgui.getCursorScreenPos();
    _ = zgui.invisibleButton(id, .{ .w = width, .h = height });
    return plot.well(zgui.getWindowDrawList(), .{ .x = origin[0], .y = origin[1], .w = width, .h = height });
}

/// Where LFO `slot` is in its cycle, as (phase, value), while a voice is
/// sounding: a free-running LFO with nothing playing modulates nothing, and
/// a moving dot would say otherwise.
fn lfoLive(synth: *const ws.dsp.PolySynth, slot: usize) ?[2]f32 {
    const monitor = &synth.monitor;
    if (monitor.env_stage[0].load(.monotonic) == ws.dsp.PolySynth.Monitor.silent) return null;
    return .{ monitor.lfo_phase[slot].load(.monotonic), monitor.lfo_value[slot].load(.monotonic) };
}

/// The newest voice's position on envelope `slot` (amp, filter, ENV 3).
fn envLive(synth: *const ws.dsp.PolySynth, slot: usize) ?widgets.EnvLive {
    const stage = synth.monitor.env_stage[slot].load(.monotonic);
    if (stage > 3) return null;
    return .{ .stage = @intCast(stage), .level = synth.monitor.env_level[slot].load(.monotonic) };
}

test "cursorSection finds the section holding a param, including a multi-field row" {
    const testing = std.testing;
    // Every param the layout lists must resolve, including the interior ids of
    // a multi-field row (a matrix row is one entry covering several ids) - a
    // cursor that lands in a gap used to leave the view with no focused card.
    inline for (.{ &synth_layout.main_sections, &synth_layout.mod_sections }) |sections| {
        for (sections, 0..) |section, index| {
            for (section.params) |entry| {
                for (0..entry.fields) |offset| {
                    const id: u16 = entry.id + @as(u16, @intCast(offset));
                    try testing.expectEqual(@as(?usize, index), cursorSection(sections, id));
                }
            }
        }
    }
    // An id no section claims is null rather than an out-of-bounds index.
    try testing.expectEqual(@as(?usize, null), cursorSection(&synth_layout.main_sections, 60_000));
}
