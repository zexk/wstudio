//! The EQ unit's own editor: the response graph, band strip, and per-band
//! controls. Split out of fx.zig because it's a self-contained rendering
//! subsystem (own coordinate-mapping helpers, own test) called from exactly
//! one place there (`drawEditor`, `if (unit.kind() == .eq) fx_eq.drawEqEditor(...)`).

const std = @import("std");
const ws = @import("wstudio");
const zgui = @import("zgui");
const spectrum_ed = @import("../../ui/editors/fx_editor.zig");
const history = @import("../../ui/history.zig");
const style = @import("../style.zig");
const widgets = @import("../widgets.zig");
const scroll = @import("../scroll.zig");
const plot = @import("../plot.zig");
const fx_view = @import("fx.zig");

const color = style.color;
const theme = &style.palette;

/// The graph yields its height to the band strip/controls under it rather
/// than pushing them off screen (see scroll.PaneFit's doc comment).
var eq_fit: scroll.PaneFit = .{};

const eq_freq_min: f32 = 20.0;
const eq_freq_max: f32 = 20_000.0;
const eq_db_min: f32 = -18.0;
const eq_db_max: f32 = 18.0;

// The separate toolbars, band strip and detail card need about 26 text
// lines below and above the graph. Keep eight more for the graph itself.
pub fn compactLayout(room: [2]f32, line: f32) bool {
    return room[1] < 34 * line and room[0] >= 49 * line;
}

pub fn drawSpectrumOptions(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, accent: [4]f32) void {
    const eq = &unit.payload.eq;
    if (widgets.choiceButton("auto gain", eq.auto_gain, accent, .{})) spectrum_ed.toggleAutoGain(&app.core, target);
    zgui.sameLine(.{ .spacing = 5 });
    if (widgets.choiceButton("analog bells", eq.analog, accent, .{})) spectrum_ed.toggleAnalog(&app.core, target);
    zgui.sameLine(.{ .spacing = 5 });
    if (widgets.choiceButton("pre-EQ spectrum", app.core.eq_spectrum_pre, accent, .{})) spectrum_ed.toggleSpectrumPre(&app.core, target);
    zgui.sameLine(.{ .spacing = 5 });
    if (widgets.choiceButton("freeze", app.core.eq_spectrum_frozen, accent, .{})) spectrum_ed.toggleSpectrumFreeze(&app.core, target);
}

pub fn drawEqEditor(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, compact: bool) void {
    ensureEqAnalyzer(app, target, unit);
    const selected_band = @min(app.core.fx_param / spectrum_ed.eq_fields_per_band, unit.payload.eq.bands.len - 1);
    drawEqGraph(app, target, unit, selected_band);
    if (!compact) zgui.spacing();
    const below_top = zgui.getCursorPosY();
    drawEqBandStrip(app, unit, selected_band, compact);
    zgui.pushStyleVar2f(.{ .idx = .window_padding, .v = .{ style.space_sm, style.space_sm } });
    if (widgets.beginCard("fx-eq-band", 0, 0)) drawEqBandControls(app, target, unit, selected_band, compact);
    widgets.endCard();
    zgui.popStyleVar(.{});
    eq_fit.settle(below_top, @intFromBool(compact));
}

pub fn ensureEqAnalyzer(app: anytype, target: spectrum_ed.EqTarget, unit: ?*ws.FxUnit) void {
    const key: u32 = switch (target) {
        .track => 0x10000 | @as(u32, app.core.eq_track),
        .master => 0x20000,
        .group => 0x30000 | @as(u32, app.core.eq_group),
    };
    const engine = app.core.session.engine;
    if (app.eq_analyzer_key) |active| {
        if (active.source == key and active.unit == unit and active.request_id == engine.spectrum_request_id) return;
    }
    if (engine.send(.{
        .set_spectrum_active = .{
            .source = switch (target) {
                .track => .track,
                .master => .master,
                .group => .group,
            },
            .track = if (target == .track) app.core.eq_track else 0,
            .group = if (target == .group) app.core.eq_group else 0,
            // See `dsp.Device.ptr`'s doc comment on `FxUnit.device` - matching
            // on the unit itself is what lets the engine tap pre/post around
            // exactly this EQ instance.
            .target = unit,
        },
    })) {
        app.eq_analyzer_key = .{ .source = key, .unit = unit, .request_id = engine.spectrum_request_id };
    }
}

const node_r: f32 = 10;
const hit_r = node_r + 4;
const node_margin = node_r + 8; // Also fits the focus and collision rings.

fn dataRect(outer: plot.Rect, tick: [2]f32) plot.Rect {
    const inner = outer.inset(node_margin, node_margin);
    const gutter = tick[0] + style.space_sm;
    return .{
        .x = inner.x + gutter,
        .y = inner.y,
        .w = @max(1, inner.w - gutter),
        .h = @max(1, inner.h - tick[1] - style.space_xs),
    };
}

fn drawAxes(draw_list: zgui.DrawList, r: plot.Rect, line: f32) void {
    const db_ticks = [_]f32{ -18, -12, -6, 0, 6, 12, 18 };
    for (db_ticks) |db| {
        const t = (db - eq_db_min) / (eq_db_max - eq_db_min);
        if (db == 0) plot.axis(draw_list, r, t) else plot.hline(draw_list, r, t);
        if (@abs(db) == 18) continue;
        if (db != 0 and r.h < (line + 2) * (if (@abs(db) == 12) @as(f32, 3) else 6)) continue;
        var buf: [8]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "{d:.0}", .{db}) catch continue;
        plot.caption(draw_list, .{ r.x - node_margin, eqDbY(r.y, r.h, db) - line * 0.5 }, label, true);
    }
    const freq_ticks = [_]struct { hz: f32, label: []const u8 }{
        .{ .hz = 20, .label = "20" },     .{ .hz = 50, .label = "50" },     .{ .hz = 100, .label = "100" }, .{ .hz = 200, .label = "200" },
        .{ .hz = 500, .label = "500" },   .{ .hz = 1000, .label = "1k" },   .{ .hz = 2000, .label = "2k" }, .{ .hz = 5000, .label = "5k" },
        .{ .hz = 10000, .label = "10k" }, .{ .hz = 20000, .label = "20k" },
    };
    for (freq_ticks) |tick| {
        const t = eqFreqX(0, 1, tick.hz);
        plot.vline(draw_list, r, t);
        const x = r.x + t * r.w - zgui.calcTextSize(tick.label, .{})[0] * 0.5;
        plot.caption(draw_list, .{ x, r.bottom() + node_margin }, tick.label, false);
    }
}

// At identical coordinates the selected band is on top, both for drawing
// and for picking. The strip still gives direct access to every band.
fn hitBand(nodes: []const [2]f32, selected: usize, mouse: [2]f32) ?usize {
    var best: f32 = hit_r;
    var hit: ?usize = null;
    // Visit the handles front to back. Only the space between rings
    // needs a nearest-centre decision.
    for (0..nodes.len) |offset| {
        const i = (selected + nodes.len - offset) % nodes.len;
        const node = nodes[i];
        const distance = std.math.hypot(mouse[0] - node[0], mouse[1] - node[1]);
        if (distance <= node_r) return i;
        if (distance < best or (distance == best and hit == null)) {
            best = distance;
            hit = i;
        }
    }
    return hit;
}

const NodeDrag = struct {
    start: [2]f32 = .{ 0, 0 },
    recorded: bool = false,

    fn point(self: NodeDrag, r: plot.Rect, delta: [2]f32) [2]f32 {
        return .{
            std.math.clamp(self.start[0] + delta[0], r.x, r.x + r.w),
            std.math.clamp(self.start[1] + delta[1], r.y, r.bottom()),
        };
    }
};
var node_drag: NodeDrag = .{};

fn drawEqGraph(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, selected_band: usize) void {
    const origin = zgui.getCursorScreenPos();
    const outer = plot.Rect{ .x = origin[0], .y = origin[1], .w = zgui.getContentRegionAvail()[0], .h = eq_fit.height(100) };
    _ = zgui.invisibleButton("eq-response-graph", .{ .w = outer.w, .h = outer.h });
    const draw_list = zgui.getWindowDrawList();
    _ = plot.well(draw_list, outer);
    const tick = zgui.calcTextSize("-12", .{});
    const r = dataRect(outer, tick);
    drawAxes(draw_list, r, tick[1]);

    if (spectrum_ed.eqSpectrumSnapshot(&app.core, target)) |snap| {
        var spectrum_points: [snap.bins.len][2]f32 = undefined;
        for (snap.bins, 0..) |db, i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(snap.bins.len - 1));
            spectrum_points[i] = r.at(t, std.math.clamp((db + 90.0) / 90.0, 0, 1));
        }
        draw_list.pathLineTo(r.at(0, 0));
        for (spectrum_points) |point| draw_list.pathLineTo(point);
        draw_list.pathLineTo(r.at(1, 0));
        draw_list.pathFillConcave(color(plot.withAlpha(theme.audio, 0.16)));
        draw_list.addPolyline(&spectrum_points, .{ .col = color(plot.withAlpha(theme.audio, 0.72)), .thickness = 1.5 });
    }

    var trace = plot.Trace.begin(draw_list, theme.rhythm, eqDbY(r.y, r.h, 0));
    for (0..257) |i| {
        const norm = @as(f32, @floatFromInt(i)) / 256;
        const freq = eq_freq_min * std.math.pow(f32, eq_freq_max / eq_freq_min, norm);
        trace.to(.{ r.x + norm * r.w, eqDbY(r.y, r.h, combinedResponseDb(&unit.payload.eq, freq)) });
    }
    trace.end();

    const bands = &unit.payload.eq.bands;
    var nodes: [ws.dsp.eq.num_eq_bands][2]f32 = undefined;
    for (&nodes, bands) |*node, band| node.* = eqBandPoint(r, band);
    const hit = if (zgui.isItemHovered(.{})) hitBand(&nodes, selected_band, zgui.getMousePos()) else null;
    for (1..nodes.len + 1) |offset| {
        const i = (selected_band + offset) % nodes.len;
        const node = nodes[i];
        const accent = if (bands[i].enabled) eqBandColor(i) else theme.fg3;
        const selected = i == selected_band;
        const hot = if (app.eq_drag_band) |drag| drag == i else hit == i;
        if (hot) {
            zgui.setMouseCursor(if (ws.dsp.eq.usesGain(bands[i].kind)) .resize_all else .resize_ew);
            draw_list.addCircleFilled(.{ .p = node, .r = hit_r, .col = color(plot.withAlpha(accent, 0.22)) });
        }
        if (spectrum_ed.bandCollides(&unit.payload.eq, i)) {
            draw_list.addCircle(.{ .p = node, .r = if (selected) 16 else 14, .col = color(theme.danger), .thickness = 1.5 });
        }
        draw_list.addCircleFilled(.{ .p = node, .r = node_r - 2, .col = color(accent) });
        draw_list.addCircle(.{ .p = node, .r = node_r, .col = color(accent), .thickness = 1 });
        if (selected) widgets.focusRing(draw_list, node, node_r, theme.focus);
        const digit = [_]u8{'1' + @as(u8, @intCast(i))};
        const size = zgui.calcTextSize(&digit, .{});
        draw_list.addText(.{ node[0] - size[0] * 0.5, node[1] - size[1] * 0.5 }, color(style.legibleOn(accent)), "{s}", .{&digit});
    }

    if (hit != null and zgui.isMouseClicked(.left)) {
        const index = hit.?;
        app.eq_drag_band = @intCast(index);
        node_drag = .{ .start = nodes[index] };
        app.core.fx_param = index * spectrum_ed.eq_fields_per_band + spectrum_ed.eq_field_freq;
    }
    const index = app.eq_drag_band orelse return;
    if (!zgui.isItemActive() or !zgui.isMouseDown(.left)) {
        app.eq_drag_band = null;
        return;
    }

    // Drag from the centre of the grabbed node. Clicking its rim or using
    // the wheel for Q alone must not change its frequency or gain.
    const x, const y = node_drag.point(r, zgui.getMouseDragDelta(.left, .{ .lock_threshold = 0 }));
    const freq_moved = @abs(nodes[index][0] - x) > 0.001;
    const gain_moved = ws.dsp.eq.usesGain(bands[index].kind) and @abs(nodes[index][1] - y) > 0.001;
    if (!freq_moved and !gain_moved and style.wheel_delta == 0) return;
    if (!node_drag.recorded) {
        history.recordFx(&app.core, target);
        node_drag.recorded = true;
    }
    const base = @as(usize, index) * spectrum_ed.eq_fields_per_band;
    if (freq_moved) spectrum_ed.setParam(&app.core, &unit.payload, base + spectrum_ed.eq_field_freq, eqXFreq(r.x, r.w, x));
    if (gain_moved) spectrum_ed.setParam(&app.core, &unit.payload, base + spectrum_ed.eq_field_gain, eqYDb(r.y, r.h, y));
    if (style.wheel_delta != 0) {
        style.wheel_consumed = true;
        const q_idx = base + spectrum_ed.eq_field_q;
        const q = bands[index].q * @exp(style.wheel_delta * 0.12);
        spectrum_ed.setParam(&app.core, &unit.payload, q_idx, q);
        app.core.fx_param = q_idx;
    }
    app.core.dirty = true;
    fx_view.syncChain(app, target);
}

fn drawEqBandStrip(app: anytype, unit: *ws.FxUnit, selected_band: usize, compact: bool) void {
    const height: f32 = 46;
    zgui.beginGroup();
    if (compact) zgui.setCursorPosY(zgui.getCursorPosY() + @floor((height - zgui.getTextLineHeight()) * 0.5));
    zgui.textDisabled("BANDS", .{});
    zgui.sameLine(.{});
    widgets.hoverHelp("Drag a node for frequency and gain; hold it and scroll for Q");
    zgui.endGroup();
    if (compact) zgui.sameLine(.{ .spacing = style.space_sm });
    const gap: f32 = 5;
    const available = zgui.getContentRegionAvail()[0];
    const columns: usize = if (available < 600) 4 else 8;
    const width = (available - gap * @as(f32, @floatFromInt(columns - 1))) / @as(f32, @floatFromInt(columns));
    for (unit.payload.eq.bands, 0..) |band, i| {
        if (i % columns != 0) zgui.sameLine(.{ .spacing = gap });
        const selected = i == selected_band;
        const accent = if (band.enabled) eqBandColor(i) else theme.fg3;
        var freq_buf: [12]u8 = undefined;
        const freq = spectrum_ed.compactHz(&freq_buf, band.freq);
        var name_buf: [24]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{d} {s}", .{ i + 1, spectrum_ed.eq_kind_specs[@intFromEnum(band.kind)].short_label }) catch continue;
        var id_buf: [24]u8 = undefined;
        const id = std.fmt.bufPrintZ(&id_buf, "##eq-band-{d}", .{i}) catch continue;
        if (widgets.choiceButtonLines(id, .{ name, freq }, selected, accent, .{ .w = width, .h = height, .idle_ink = accent })) {
            app.core.fx_param = i * spectrum_ed.eq_fields_per_band + spectrum_ed.eq_field_freq;
            app.core.eq_band_select = false;
        }
    }
}

fn bandChoice(label: [:0]const u8, active: bool, accent: [4]f32, focused: bool, height: f32) bool {
    const clicked = widgets.choiceButton(label, active, accent, .{ .h = height });
    if (focused) widgets.focusRect(zgui.getWindowDrawList(), zgui.getItemRectMin(), zgui.getItemRectMax(), style.item_rounding, accent);
    return clicked;
}

fn drawEqBandControls(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, band_index: usize, compact: bool) void {
    const band = &unit.payload.eq.bands[band_index];
    const accent = eqBandColor(band_index);
    var title_buf: [64]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "Band {d}  {s}", .{ band_index + 1, spectrum_ed.eq_kind_specs[@intFromEnum(band.kind)].title }) catch return;
    widgets.sectionTitle(title, accent);
    zgui.sameLine(.{ .spacing = style.space_md });
    var enabled = band.enabled;
    if (widgets.toggle("ENABLED", &enabled)) {
        history.recordFx(&app.core, target);
        unit.payload.eq.setEnabled(band_index, enabled);
        app.core.dirty = true;
        fx_view.syncChain(app, target);
    }
    if (compact) {
        var choices_w: f32 = 0;
        for (spectrum_ed.eq_kind_specs) |entry| choices_w += zgui.calcTextSize(entry.action_label, .{})[0] + 2 * zgui.getStyle().frame_padding[0] + 5;
        zgui.sameLine(.{ .spacing = style.space_md });
        zgui.setCursorPosX(zgui.getCursorPosX() + @max(0, zgui.getContentRegionAvail()[0] - (choices_w - 5)));
    } else widgets.rule();

    const base = band_index * spectrum_ed.eq_fields_per_band;
    const focus: ?usize = if (app.core.eq_band_select) null else app.core.fx_param;
    const kind_idx = base + spectrum_ed.eq_field_kind;
    for (spectrum_ed.eq_kind_specs, 0..) |entry, i| {
        if (i > 0) zgui.sameLine(.{ .spacing = 5 });
        const active = @intFromEnum(band.kind) == i;
        if (bandChoice(entry.action_label, active, accent, active and focus == kind_idx, if (compact) 0 else 32) and !active) {
            history.noteFxNudge(&app.core, target, app.core.fx_focus, kind_idx);
            spectrum_ed.setParam(&app.core, &unit.payload, kind_idx, @floatFromInt(i));
            app.core.fx_param = kind_idx;
            app.core.dirty = true;
            fx_view.syncChain(app, target);
        }
    }
    if (!compact) zgui.spacing();

    const freq_idx = base + spectrum_ed.eq_field_freq;
    const q_idx = base + spectrum_ed.eq_field_q;
    const gain_idx = base + spectrum_ed.eq_field_gain;
    const dyn_idx = base + spectrum_ed.eq_field_dyn_enabled;
    const threshold_idx = base + spectrum_ed.eq_field_dyn_threshold;
    const amount_idx = base + spectrum_ed.eq_field_dyn_amount;
    // One strip, the way an EQ band's controls sit on hardware: a second row
    // is height the graph above has to give up.
    drawEqKnob(app, target, unit, freq_idx, "freq", "%.0f Hz", true);
    zgui.sameLine(.{ .spacing = style.space_md });
    drawEqKnob(app, target, unit, q_idx, "q", "%.2f", true);
    zgui.sameLine(.{ .spacing = style.space_md });
    if (ws.dsp.eq.usesGain(band.kind)) {
        drawEqKnob(app, target, unit, gain_idx, "gain", "%.1f dB", false);
        if (band.dyn_enabled) {
            zgui.sameLine(.{ .spacing = style.space_md });
            drawEqKnob(app, target, unit, threshold_idx, "dyn thresh", "%.1f dB", false);
            zgui.sameLine(.{ .spacing = style.space_md });
            drawEqKnob(app, target, unit, amount_idx, "dyn amount", "%.1f dB", false);
        }
    } else drawEqSlope(app, target, unit, gain_idx);
    // Keyboard navigation still visits the saved dynamic settings when
    // their dials are hidden. Show the focused value in the reserved space.
    if (!band.dyn_enabled and (focus == threshold_idx or focus == amount_idx)) {
        const threshold = focus == threshold_idx;
        var buf: [24]u8 = undefined;
        var display_buf: [32]u8 = undefined;
        const value = spectrum_ed.formatValue(&app.core, &buf, &unit.payload, focus.?);
        zgui.sameLine(.{ .spacing = style.space_md });
        zgui.alignTextToFramePadding();
        zgui.textColored(accent, "{s} {s}", .{ if (threshold) "dyn thresh" else "dyn amount", widgets.setNumber(&display_buf, value) });
    }
    if (compact) {
        // Reserve all five cells so toggling dynamics never moves its button.
        zgui.sameLine(.{ .spacing = style.space_md });
        zgui.setCursorPosX(zgui.getStyle().window_padding[0] + 5 * (widgets.knobCellW() + style.space_md));
    } else zgui.spacing();

    const solo_idx = base + spectrum_ed.eq_field_solo;
    if (bandChoice("solo", band.solo, accent, focus == solo_idx, 0)) {
        history.recordFx(&app.core, target);
        spectrum_ed.setParam(&app.core, &unit.payload, solo_idx, if (band.solo) 0 else 1);
        app.core.fx_param = solo_idx;
        app.core.dirty = true;
    }

    const stereo_idx = base + spectrum_ed.eq_field_stereo_mode;
    inline for (.{ "stereo", "mid", "side" }, 0..) |name, i| {
        zgui.sameLine(.{ .spacing = 5 });
        const active = @intFromEnum(band.stereo_mode) == i;
        if (bandChoice(name, active, accent, active and focus == stereo_idx, 0) and !active) {
            history.recordFx(&app.core, target);
            spectrum_ed.setParam(&app.core, &unit.payload, stereo_idx, @floatFromInt(i));
            app.core.fx_param = stereo_idx;
            app.core.dirty = true;
        }
    }

    if (ws.dsp.eq.usesGain(band.kind)) {
        zgui.sameLine(.{ .spacing = style.space_md });
        if (bandChoice("dynamic", band.dyn_enabled, accent, focus == dyn_idx, 0)) {
            history.recordFx(&app.core, target);
            spectrum_ed.setParam(&app.core, &unit.payload, dyn_idx, if (band.dyn_enabled) 0 else 1);
            app.core.fx_param = dyn_idx;
            app.core.dirty = true;
        }
    } else if (focus == dyn_idx) {
        zgui.sameLine(.{ .spacing = style.space_md });
        zgui.alignTextToFramePadding();
        zgui.textColored(accent, "dynamic unavailable", .{});
    }
}

fn drawEqSlope(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, index: usize) void {
    const value = spectrum_ed.getParam(&unit.payload, index);
    const range = spectrum_ed.paramRange(&app.core, &unit.payload, index);
    var label_buf: [48]u8 = undefined;
    const label = std.fmt.bufPrintZ(&label_buf, "slope##eq-control-{d}", .{index}) catch return;
    var display_buf: [24]u8 = undefined;
    const display = std.fmt.bufPrint(&display_buf, "{d:.0} dB/oct", .{value * 12.0}) catch return;
    const focused = !app.core.eq_band_select and app.core.fx_param == index;
    const delta = widgets.stepperCell("slope", label, display, eqBandColor(index / spectrum_ed.eq_fields_per_band), focused, 0);
    const next = std.math.clamp(value + @as(f32, @floatFromInt(delta)), range[0], range[1]);
    applyControl(app, target, unit, index, next, .{ .changed = next != value });
}

fn drawEqKnob(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, index: usize, label_text: []const u8, format: [:0]const u8, logarithmic: bool) void {
    var value = spectrum_ed.getParam(&unit.payload, index);
    const range = spectrum_ed.paramRange(&app.core, &unit.payload, index);
    var label_buf: [64]u8 = undefined;
    const label = std.fmt.bufPrintZ(&label_buf, "{s}##eq-control-{d}", .{ label_text, index }) catch return;
    const focused = !app.core.eq_band_select and app.core.fx_param == index;
    const accent = eqBandColor(index / spectrum_ed.eq_fields_per_band);
    const result = widgets.stackedKnob(label_text, label, .{ .v = &value, .min = range[0], .max = range[1], .cfmt = format, .accent = accent, .focused = focused, .logarithmic = logarithmic }, widgets.knobCellW(), if (focused) accent else theme.fg2);
    applyControl(app, target, unit, index, value, result);
}

fn applyControl(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, index: usize, value: f32, result: widgets.KnobResult) void {
    if (result.changed) {
        history.noteFxNudge(&app.core, target, app.core.fx_focus, index);
        spectrum_ed.setParam(&app.core, &unit.payload, index, value);
        app.core.fx_param = index;
        app.core.dirty = true;
        fx_view.syncChain(app, target);
    }
    if (result.activated) {
        app.core.fx_param = index;
        app.core.eq_band_select = false;
    }
    if (result.reset) {
        app.core.fx_param = index;
        app.core.eq_band_select = false;
        spectrum_ed.resetMouseParam(&app.core, target);
    }
}

/// Band identity comes from the theme's six pure hues - the bright tier of the
/// track rotation (`tracks[10..16]`), the only slots saturated enough to carry
/// a label and still read as a node on the curve. Eight bands over six hues, so
/// the second lap is tinted toward the text color to keep 7-8 apart from 1-2.
fn eqBandColor(index: usize) [4]f32 {
    const hue = theme.tracks[10 + index % 6];
    return if (index % 12 < 6) hue else style.mixColor(hue, theme.fg0, 0.45);
}

fn eqBandPoint(r: plot.Rect, band: anytype) [2]f32 {
    return .{
        eqFreqX(r.x, r.w, band.freq),
        eqDbY(r.y, r.h, if (ws.dsp.eq.usesGain(band.kind)) band.gain_db else 0),
    };
}

fn eqFreqX(origin_x: f32, width: f32, freq: f32) f32 {
    const norm = std.math.log10(std.math.clamp(freq, eq_freq_min, eq_freq_max) / eq_freq_min) /
        std.math.log10(eq_freq_max / eq_freq_min);
    return origin_x + norm * width;
}

fn eqXFreq(origin_x: f32, width: f32, x: f32) f32 {
    const norm = std.math.clamp((x - origin_x) / width, 0, 1);
    return eq_freq_min * std.math.pow(f32, eq_freq_max / eq_freq_min, norm);
}

fn eqDbY(origin_y: f32, height: f32, db: f32) f32 {
    const norm = (std.math.clamp(db, eq_db_min, eq_db_max) - eq_db_min) / (eq_db_max - eq_db_min);
    return origin_y + (1.0 - norm) * height;
}

fn eqYDb(origin_y: f32, height: f32, y: f32) f32 {
    const norm = 1.0 - std.math.clamp((y - origin_y) / height, 0, 1);
    return eq_db_min + norm * (eq_db_max - eq_db_min);
}

/// Combined curve in dB, delegating each band's magnitude to
/// `eq_mod.bandMagnitude` - the same helper `recomputeAutoGain` uses, so the
/// on-screen curve and the auto-gain estimate can never disagree about what
/// a band's response actually is (this used to be its own hand-rolled copy
/// of the biquad-magnitude math, which had no idea `.tiltshelf` needs two
/// different coefficient sets multiplied together).
fn combinedResponseDb(eq: *const ws.dsp.eq.ParametricEq, freq: f32) f32 {
    var total_mag: f32 = 1.0;
    for (&eq.bands) |*band| if (band.enabled) {
        total_mag *= ws.dsp.eq.bandMagnitude(band, freq, eq.sr);
    };
    const makeup = if (eq.auto_gain) eq.auto_gain_db else 0;
    return 20.0 * std.math.log10(@max(1.0e-6, total_mag)) + makeup;
}

test "EQ fits both minimum heights with the spectrum options on the title row" {
    for ([_]f32{ 600, 700 }) |height| {
        const remaining = height - 76 - 34 - 2 * style.space_md - (36 + 2 * style.space_sm);
        try std.testing.expect(compactLayout(.{ 928, remaining }, 17));
        try std.testing.expect(compactLayout(.{ 928, remaining - 12 }, 17));
    }
    try std.testing.expect(!compactLayout(.{ 1408, 706 }, 17));
    try std.testing.expect(!compactLayout(.{ 700, 406 }, 17));
}

test "every EQ band gets a distinct color in every theme" {
    // Eight bands over six hues: the tinted second lap is what keeps 7 and 8
    // from being drawn in band 1 and 2's color on the same curve. This also
    // fails if a theme's six hues are not themselves distinct, which is how
    // Dracula's blue was caught duplicating its cyan.
    for (std.meta.tags(ws.theme_identity.Name)) |name| {
        style.selectIdentity(ws.theme_identity.get(name).*);
        var seen: [ws.dsp.eq.num_eq_bands][4]f32 = undefined;
        for (&seen, 0..) |*slot, i| {
            slot.* = eqBandColor(i);
            for (seen[0..i]) |prev| try std.testing.expect(!std.meta.eql(prev, slot.*));
        }
    }
    style.selectIdentity(ws.theme_identity.patina);
}

test "EQ handles fit inside the graph and clear both tick label gutters" {
    for ([_]f32{ 100, 160, 300 }) |h| {
        const outer = plot.Rect{ .x = 16, .y = 185, .w = 928, .h = h };
        const r = dataRect(outer, .{ 20, 17 });
        for ([_]f32{ eq_freq_min, eq_freq_max }) |freq| {
            for ([_]f32{ eq_db_min, eq_db_max }) |db| {
                const p = eqBandPoint(r, .{ .freq = freq, .gain_db = db, .kind = ws.dsp.eq.BandKind.peak });
                try std.testing.expect(p[0] - node_margin >= outer.x + 20);
                try std.testing.expect(p[0] + node_margin <= outer.x + outer.w);
                try std.testing.expect(p[1] - node_margin >= outer.y);
                try std.testing.expect(p[1] + node_margin <= outer.bottom() - 17);
            }
        }
    }
}

test "EQ hit test follows the front band and stops at the hover halo" {
    const nodes = [_][2]f32{ .{ 50, 80 }, .{ 50, 80 }, .{ 140, 50 } };
    try std.testing.expectEqual(@as(?usize, 1), hitBand(&nodes, 1, .{ 50, 80 }));
    try std.testing.expectEqual(@as(?usize, 1), hitBand(&nodes, 2, .{ 50, 80 }));
    try std.testing.expectEqual(@as(?usize, 0), hitBand(&nodes, 0, .{ 50, 80 + hit_r }));
    try std.testing.expectEqual(@as(?usize, 2), hitBand(&nodes, 0, .{ 139, 50 }));
    try std.testing.expectEqual(@as(?usize, null), hitBand(&nodes, 0, .{ 139, 50 + hit_r + 1 }));
}

test "EQ dragging keeps the grab offset and stops at the data edges" {
    const r = plot.Rect{ .x = 60, .y = 200, .w = 860, .h = 100 };
    const drag = NodeDrag{ .start = .{ 120, 250 } };
    try std.testing.expectEqual(drag.start, drag.point(r, .{ 0, 0 }));
    try std.testing.expectEqual([2]f32{ 124, 249 }, drag.point(r, .{ 4, -1 }));
    try std.testing.expectEqual([2]f32{ 60, 300 }, drag.point(r, .{ -100, 90 }));
    try std.testing.expectEqual([2]f32{ 920, 200 }, drag.point(r, .{ 900, -60 }));
}

test "EQ pixel mapping round-trips a frequency and a gain" {
    const testing = std.testing;
    // The curve is log-frequency, linear-dB; a drag reads pixels back through
    // the inverse, so a mapping that is not each other's inverse moves a band
    // under the mouse. 20 Hz sits at the left edge, 20 kHz at the right.
    const origin = [2]f32{ 100, 50 };
    const size = [2]f32{ 800, 300 };
    try testing.expectApproxEqAbs(origin[0], eqFreqX(origin[0], size[0], eq_freq_min), 0.01);
    try testing.expectApproxEqAbs(origin[0] + size[0], eqFreqX(origin[0], size[0], eq_freq_max), 0.01);
    for ([_]f32{ 20, 100, 440, 1000, 5000, 20_000 }) |freq| {
        const back = eqXFreq(origin[0], size[0], eqFreqX(origin[0], size[0], freq));
        try testing.expectApproxEqRel(freq, back, 0.001);
    }
    // 0 dB is the middle line, +18 the top (y grows downward).
    try testing.expectApproxEqAbs(origin[1] + size[1] / 2, eqDbY(origin[1], size[1], 0), 0.01);
    try testing.expectApproxEqAbs(origin[1], eqDbY(origin[1], size[1], eq_db_max), 0.01);
    for ([_]f32{ -18, -6, 0, 6, 18 }) |db| {
        const back = eqYDb(origin[1], size[1], eqDbY(origin[1], size[1], db));
        try testing.expectApproxEqAbs(db, back, 0.01);
    }
    // Out of range clamps to an edge rather than drawing off the curve.
    try testing.expectApproxEqAbs(origin[0], eqFreqX(origin[0], size[0], 1), 0.01);
    try testing.expectApproxEqAbs(origin[1] + size[1], eqDbY(origin[1], size[1], -40), 0.01);
}

test "effect plot combines EQ bands with the applied auto gain" {
    var eq = ws.dsp.eq.ParametricEq.init(48_000);
    eq.setType(3, .lowshelf, 1);
    eq.setGain(3, 12);
    eq.setAutoGain(true);
    var buf: [4800 * 2]ws.types.Sample = undefined;
    for (0..4800) |i| {
        const x = 0.1 * @sin(2 * std.math.pi * @as(f32, @floatFromInt(i % 48)) / 48);
        buf[i * 2] = x;
        buf[i * 2 + 1] = x;
    }
    eq.processBlock(&buf);
    var energy: f32 = 0;
    for (buf[4800..]) |x| energy += x * x;
    const measured = 10 * @log10(energy / (2400 * 0.01));
    try std.testing.expectApproxEqAbs(measured, combinedResponseDb(&eq, 1000), 0.02);
}
