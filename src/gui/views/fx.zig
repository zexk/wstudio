const std = @import("std");
const ws = @import("wstudio");
const gate_mod = ws.dsp.gate;
const zgui = @import("zgui");
const icons = @import("../../ui/icons.zig");
const completeUtf8Prefix = @import("../../ui/format.zig").completeUtf8Prefix;
const spectrum_ed = @import("../../ui/editors/fx_editor.zig");
const history = @import("../../ui/history.zig");
const style = @import("../style.zig");
const widgets = @import("../widgets.zig");
const scroll = @import("../scroll.zig");
const graph = @import("../plot.zig");
const meters = @import("../meters.zig");
const fx_eq = @import("fx_eq.zig");

const color = style.color;
const rgb = style.rgb;
const theme = &style.palette;

/// The empty chain's monitor yields its height to the controls under it
/// rather than pushing them off screen (see scroll.PaneFit). The EQ editor's
/// own graph has an identical fit in fx_eq.zig - they never share a frame, so
/// a trim measured for one has nothing to say about the other.
/// The effect display sizes itself off `gridCeiling` instead, because its param
/// cards stretch - measuring content that grows into whatever the e gives
/// back would leave the two chasing each other.
var monitor_fit: scroll.PaneFit = .{};

pub fn draw(app: anytype) void {
    const target = spectrum_ed.currentTarget(&app.core);
    const fx = spectrum_ed.fxPtr(&app.core, target) orelse {
        zgui.textDisabled("FX chain unavailable", .{});
        return;
    };
    if (fx.units.items.len > 0) app.core.fx_focus = @min(app.core.fx_focus, fx.units.items.len - 1);

    drawSignalChain(app, target, fx);
    zgui.spacing();

    if (spectrum_ed.focusedUnit(&app.core, fx)) |unit| {
        drawEditor(app, target, unit);
    } else {
        drawEmptyState(app, target);
    }
}

fn targetAccent(target: spectrum_ed.EqTarget) [4]f32 {
    return switch (target) {
        .track => theme.focus,
        .master => theme.audio,
        .group => theme.routing,
    };
}

const slot_text_x: f32 = 14;
const ChainLayout = struct {
    visible: usize,
    pitch: f32,

    fn init(room: f32, link: f32, label: f32, count: usize) ChainLayout {
        const minimum = link + slot_text_x + label + style.space_sm;
        const capacity: usize = @intFromFloat(@max(1, @floor(room / minimum)));
        const visible = @min(capacity, count);
        const fit = @floor(room / @as(f32, @floatFromInt(@max(visible, 1))));
        return .{ .visible = visible, .pitch = @max(minimum, @min(link + 68, fit)) };
    }

    fn scrollTo(self: ChainLayout, index: usize, current: f32) f32 {
        const left = @as(f32, @floatFromInt(index + 1 -| self.visible)) * self.pitch;
        const right = @as(f32, @floatFromInt(index)) * self.pitch;
        return std.math.clamp(current, left, right);
    }
};

const ChainCursor = struct { index: usize, layout: ChainLayout };
var last_chain_slot: ?ChainCursor = null;

fn drawSignalChain(app: anytype, target: spectrum_ed.EqTarget, fx: *ws.Fx) void {
    chainText("IN", theme.fg3);
    const gap = style.space_xs;
    const count = fx.units.items.len;
    const can_add = count < ws.Fx.max_units;
    var slot_action: ?SlotAction = null;
    if (count > 0) {
        zgui.sameLine(.{ .spacing = gap });
        const tail = zgui.calcTextSize("OUT", .{})[0] + style.space_sm +
            (if (can_add) zgui.getFrameHeight() + 3 * style.space_sm else 0);
        const link = zgui.calcTextSize(icons.next, .{})[0] + 2 * gap;
        var widest: f32 = 0;
        for (fx.units.items) |unit| widest = @max(widest, zgui.calcTextSize(spectrum_ed.stripLabel(unit.kind()), .{})[0]);
        const layout = ChainLayout.init(zgui.getContentRegionAvail()[0] + gap - tail, link, widest, count);
        const overflow = count > layout.visible;
        // Only the slots scroll. IN, Add and OUT stay within reach at either end.
        if (overflow) {
            _ = zgui.beginChild("fx-chain", .{
                .w = @as(f32, @floatFromInt(layout.visible)) * layout.pitch - gap,
                .h = slot_h + zgui.getStyle().scrollbar_size,
                .window_flags = .{ .horizontal_scrollbar = true, .no_background = true },
            });
            // Follow changes of focus, leaving the scrollbar free to browse by hand.
            const cursor = ChainCursor{ .index = app.core.fx_focus, .layout = layout };
            if (zgui.isWindowAppearing() or last_chain_slot == null or !std.meta.eql(last_chain_slot.?, cursor))
                zgui.setScrollX(layout.scrollTo(cursor.index, zgui.getScrollX()));
            last_chain_slot = cursor;
        }
        for (fx.units.items, 0..) |unit, i| {
            if (i != 0) zgui.sameLine(.{ .spacing = gap });
            chainText(icons.next, theme.fg3);
            zgui.sameLine(.{ .spacing = gap });
            slot_action = drawSlot(app, target, unit, i, layout.pitch - link) orelse slot_action;
        }
        if (overflow) zgui.endChild();
    }
    if (can_add) {
        zgui.sameLine(.{ .spacing = style.space_sm });
        zgui.setCursorPosY(zgui.getCursorPosY() + @floor((slot_h - zgui.getFrameHeight()) * 0.5));
        if (widgets.iconButton(icons.plus ++ "##fx-chain-add", "")) spectrum_ed.openPicker(&app.core, target);
    }
    zgui.sameLine(.{ .spacing = style.space_sm });
    chainText("OUT", theme.fg3);

    if (slot_action) |action| {
        spectrum_ed.setFocus(&app.core, target, action.index);
        switch (action.kind) {
            .bypass => spectrum_ed.toggleBypass(&app.core, target),
            .remove => spectrum_ed.removeFocused(&app.core, target),
        }
    }
}

/// Height of one chain slot; everything else on the strip centres in it.
const slot_h: f32 = 36;

fn chainText(text: []const u8, ink: [4]f32) void {
    const size = zgui.calcTextSize(text, .{});
    const origin = zgui.getCursorScreenPos();
    zgui.dummy(.{ .w = size[0], .h = slot_h });
    zgui.getWindowDrawList().addText(.{ origin[0], origin[1] + @floor((slot_h - size[1]) * 0.5) }, color(ink), "{s}", .{text});
}

const SlotAction = struct { index: usize, kind: enum { bypass, remove } };

fn drawSlot(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, index: usize, width: f32) ?SlotAction {
    const origin = zgui.getCursorScreenPos();
    var id_buf: [32]u8 = undefined;
    const id = std.fmt.bufPrintZ(&id_buf, "fx-slot-{d}", .{index}) catch return null;
    const clicked = zgui.invisibleButton(id, .{ .w = width, .h = slot_h });
    const hovered = zgui.isItemHovered(.{});
    if (hovered) zgui.setMouseCursor(.hand);
    const selected = app.core.fx_focus == index;
    const draw_list = zgui.getWindowDrawList();
    const accent = if (unit.bypassed) theme.fg3 else kindAccent(unit.kind());
    const fill = if (selected) (if (hovered) theme.bg5 else theme.bg4) else if (hovered) theme.bg3 else theme.bg2;
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + width, origin[1] + slot_h }, .col = color(fill), .rounding = style.item_rounding });
    draw_list.addRect(.{ .pmin = origin, .pmax = .{ origin[0] + width, origin[1] + slot_h }, .col = color(if (selected) theme.focus else theme.line), .rounding = style.item_rounding, .thickness = if (selected) 2 else 1 });
    draw_list.addText(.{ origin[0] + slot_text_x, origin[1] + @floor((slot_h - zgui.getTextLineHeight()) * 0.5) }, color(if (unit.bypassed) theme.fg3 else theme.fg0), "{s}", .{spectrum_ed.stripLabel(unit.kind())});
    // On the leading edge, where the pickers and the tracks view mark a row.
    widgets.accentMark(draw_list, .{ origin[0] + 5, origin[1] + 9 }, .{ origin[0] + 8, origin[1] + slot_h - 9 }, accent);
    if (clicked and !selected) spectrum_ed.setFocus(&app.core, target, index);
    var action: ?SlotAction = null;
    if (zgui.beginPopupContextItem()) {
        if (zgui.menuItem(if (unit.bypassed) "Enable" else "Bypass", .{ .shortcut = "b", .selected = unit.bypassed })) action = .{ .index = index, .kind = .bypass };
        if (zgui.menuItem("Remove", .{ .shortcut = "x" })) action = .{ .index = index, .kind = .remove };
        zgui.endPopup();
    }
    if (zgui.beginDragDropSource(.{})) {
        _ = zgui.setDragDropPayload("WSTUDIO_FX_SLOT", std.mem.asBytes(&index), .once);
        zgui.text("Move {s}", .{spectrum_ed.stripLabel(unit.kind())});
        zgui.endDragDropSource();
    }
    if (zgui.beginDragDropTarget()) {
        if (zgui.acceptDragDropPayload("WSTUDIO_FX_SLOT", .{})) |payload| {
            if (payload.delivery and payload.data_size == @sizeOf(usize)) {
                const bytes = @as([*]const u8, @ptrCast(payload.data.?))[0..@sizeOf(usize)];
                const source = std.mem.bytesToValue(usize, bytes);
                spectrum_ed.setFocus(&app.core, target, source);
                spectrum_ed.moveFocusedTo(&app.core, target, index);
            }
        }
        zgui.endDragDropTarget();
    }
    return action;
}

const kindAccent = style.fxKindAccent;

fn drawEditor(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit) void {
    const accent = kindAccent(unit.kind());
    const compact_eq = unit.kind() == .eq and fx_eq.compactLayout(zgui.getContentRegionAvail(), zgui.getTextLineHeight());
    zgui.alignTextToFramePadding();
    zgui.textColored(accent, "{s}", .{spectrum_ed.editorTitle(unit.kind())});
    if (unit.bypassed) {
        zgui.sameLine(.{ .spacing = style.space_md });
        zgui.textColored(theme.danger, "BYPASSED", .{});
    }
    if (compact_eq) {
        zgui.sameLine(.{ .spacing = style.space_md });
        fx_eq.drawSpectrumOptions(app, target, unit, accent);
    }
    // Window-control position: bypass and remove sit at the right edge, the
    // close-style x last, where a mouse user reaches for it.
    const button_w = zgui.getFrameHeight() + 2 * style.space_sm;
    zgui.sameLine(.{});
    zgui.setCursorPosX(zgui.getCursorPosX() + @max(0, zgui.getContentRegionAvail()[0] - (2 * button_w + 5)));
    if (widgets.activeIconButton(icons.bypass ++ "##fx-bypass", "Bypass  b", unit.bypassed, theme.danger)) spectrum_ed.toggleBypass(&app.core, target);
    zgui.sameLine(.{ .spacing = 5 });
    zgui.pushStyleColor4f(.{ .idx = .button_hovered, .c = theme.danger });
    const removed = widgets.iconButton(icons.close ++ "##fx-remove", "Remove effect  x");
    if (removed) spectrum_ed.removeFocused(&app.core, target);
    zgui.popStyleColor(.{});
    if (removed) return;
    if (unit.kind() == .eq) {
        if (compact_eq) {
            zgui.separator();
        } else {
            widgets.rule();
            fx_eq.drawSpectrumOptions(app, target, unit, accent);
            widgets.rule();
        }
        fx_eq.drawEqEditor(app, target, unit, compact_eq);
    } else {
        // Only the filter's display puts a spectrum behind its curve, so it is
        // the only non-EQ unit worth running the analyzer for.
        if (unit.kind() == .filter) fx_eq.ensureEqAnalyzer(app, target, unit);
        const param_count = spectrum_ed.visibleParamCount(&app.core, unit.kind(), &unit.payload);
        const grouped = spectrum_ed.paramGroups(unit.kind()).len > 0;
        const area = zgui.getContentRegionAvail();
        const plan = planGroups(unit.kind(), param_count, area[0], widgets.knobCellW());
        const spacing = zgui.getStyle().item_spacing[1];
        const compact = plan.len > 1 and needsCompactGrid(area[1], plan.len, zgui.getTextLineHeight(), spacing);
        const reserve = gridCeiling(plan.len, spacing) + 2 * spacing;
        if (compact) zgui.separator() else widgets.rule();
        drawEffectDisplay(app, target, unit, reserve, compact);
        if (!compact) zgui.spacing();
        if (grouped) drawGroupedGrid(app, target, unit, plan, param_count, compact) else drawPluginGrid(app, target, unit, param_count);
    }
}

/// Inset the pane keeps clear on every side, so nothing it draws touches the
/// rounded corners.
const display_pad: f32 = 12;

fn drawEffectDisplay(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, grid_reserve: f32, compact: bool) void {
    const size = zgui.getContentRegionAvail();
    // The pane is one box with at most two stacked regions: a plot on top and
    // a strip of live meters under it. They are laid out from the same height
    // so neither can be drawn over the other, and each carries only the chrome
    // its own axes justify - grid and axis labels belong to the plot, and a
    // meter has no axes at all.
    var text_buf: [3][20]u8 = undefined;
    var row_buf: [3]MeterRow = undefined;
    const rows = meterRows(unit, &row_buf, &text_buf);
    const display = DisplayLayout.init(zgui.getTextLineHeight(), rows.len, compact);
    const title_h = display.title_h;
    const meter_h = display.meter_h;

    // The cards below are a unit: whatever they need at their tallest is
    // theirs, and the display keeps the rest instead of taking a fixed share
    // and pushing the last row off the window (see the sampler's pane in
    // scroll.PaneFit for the same rule where the panels are content-sized).
    // Only a plot has any use for the leftover: meters and a lone caption are
    // content-sized, and stretching the box around them just floats them in
    // the middle of an empty rectangle.
    const room = size[1] - grid_reserve;
    // A window too short for a readable curve keeps the meters alone.
    const has_plot = showsEffectCurve(unit.kind()) and room >= title_h + meter_h + 72;
    const height = if (has_plot) room else title_h + meter_h;
    const origin = zgui.getCursorScreenPos();
    _ = zgui.invisibleButton("fx-effect-display", .{ .w = size[0], .h = height });
    const draw_list = zgui.getWindowDrawList();
    const accent = kindAccent(unit.kind());
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + size[0], origin[1] + height }, .col = color(theme.bg0), .rounding = style.panel_rounding });

    draw_list.addText(.{ origin[0] + display_pad, origin[1] + display.pad_y }, color(theme.fg2), "{s}", .{if (has_plot or rows.len > 0) spectrum_ed.effectSpec(unit.kind()).display_label else spectrum_ed.effectSpec(unit.kind()).description});
    // The vertical axis is named on the title row rather than inside the plot:
    // a corner label lands on the curve itself for half the shapes drawn here
    // (a compressor's knee ends top-right, a reverb tail starts there).
    if (has_plot) {
        const y_label = plotAxes(unit.kind()).y;
        const y_w = zgui.calcTextSize(y_label, .{})[0];
        draw_list.addText(.{ origin[0] + size[0] - display_pad - y_w, origin[1] + display.pad_y }, color(theme.fg3), "{s}", .{y_label});
        const plot = Rect{
            .x = origin[0] + display_pad,
            .y = origin[1] + title_h,
            .w = size[0] - 2 * display_pad,
            .h = height - title_h - meter_h - display_pad,
        };
        if (plot.h > 0 and plot.w > 0) drawEffectPlot(app, target, draw_list, plot, unit, accent);
    }
    if (rows.len > 0) {
        const box = Rect{
            .x = origin[0] + display_pad,
            .y = origin[1] + height - meter_h,
            .w = size[0] - 2 * display_pad,
            .h = meter_h,
        };
        drawMeterStack(draw_list, box, rows, display.row_h, accent);
    }
}

const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

fn drawEffectPlot(app: anytype, target: spectrum_ed.EqTarget, draw_list: zgui.DrawList, region: Rect, unit: *ws.FxUnit, accent: [4]f32) void {
    const axes = plotAxes(unit.kind());
    // The horizontal axis gets a strip of its own under the curve, for the
    // same reason the vertical one is named on the title row.
    const label_h = zgui.getTextLineHeight() + 4;
    const plot = Rect{ .x = region.x, .y = region.y, .w = region.w, .h = region.h - label_h };
    if (plot.h <= 0) return;
    draw_list.addText(.{ plot.x, plot.y + plot.h + 4 }, color(theme.fg3), "{s}", .{axes.x_lo});
    if (axes.x_hi.len > 0) {
        const hi_w = zgui.calcTextSize(axes.x_hi, .{})[0];
        draw_list.addText(.{ plot.x + plot.w - hi_w, plot.y + plot.h + 4 }, color(theme.fg3), "{s}", .{axes.x_hi});
    }
    graph.grid(draw_list, .{ .x = plot.x, .y = plot.y, .w = plot.w, .h = plot.h }, 4, 4);

    // Only the filter reads frequency across, so only the filter can put a
    // spectrum behind its curve. Over a transfer plot the trace shares an axis
    // with nothing and reads as a second, wrong curve.
    if (unit.kind() == .filter) {
        const spectrum = switch (target) {
            .track => app.core.session.engine.trackSpectrumSnapshot(app.core.eq_track),
            .master => app.core.session.engine.masterSpectrumSnapshot(),
            .group => app.core.session.engine.groupSpectrumSnapshot(app.core.eq_group),
        };
        if (spectrum) |snap| {
            var spectrum_points: [snap.bins.len][2]f32 = undefined;
            for (snap.bins, 0..) |db, i| {
                const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(snap.bins.len - 1));
                const level = std.math.clamp((db + 90) / 90, 0, 1);
                spectrum_points[i] = .{ plot.x + t * plot.w, plot.y + (1 - level) * plot.h };
            }
            draw_list.addPolyline(&spectrum_points, .{ .col = color(.{ theme.audio[0], theme.audio[1], theme.audio[2], 0.42 }), .thickness = 1.5 });
        }
    }

    // Sampled far denser than the curve's own detail: at 65 points the
    // reverb's 26-half-cycle tail aliased into an irregular sawtooth and the
    // crusher's 2^(bits-1) staircase collapsed onto the diagonal, so a
    // default 8-bit crush was drawn as a bypass line.
    var points: [curve_intervals + 1][2]f32 = undefined;
    for (&points, 0..) |*point, i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(points.len - 1));
        const y = switch (unit.kind()) {
            .filter => filterDisplayValue(&unit.payload.filter, t),
            .amp => ampDisplayValue(&unit.payload.amp, t),
            .crossover => crossoverDisplayValue(&unit.payload.crossover, t),
            .chorus => modDisplayValue(unit.payload.chorus.rate_hz, unit.payload.chorus.depth_ms / ws.dsp.chorus.max_depth_ms, t),
            .phaser => modDisplayValue(unit.payload.phaser.rate_hz, unit.payload.phaser.depth, t),
            .flanger => modDisplayValue(unit.payload.flanger.rate_hz, unit.payload.flanger.depth, t),
            .sat => satDisplayValue(&unit.payload.sat, t),
            .clipper => clipperDisplayValue(&unit.payload.clipper, t),
            .comp => compDisplayValue(&unit.payload.comp, t),
            .delay => delayDisplayValue(&unit.payload.delay, t),
            .pitch_shift => pitchShiftDisplayValue(&unit.payload.pitch_shift, t),
            .gate => gateDisplayValue(&unit.payload.gate, t),
            .expander => expanderDisplayValue(&unit.payload.expander, t),
            .limiter => limiterDisplayValue(&unit.payload.limiter, t),
            .crush => crushDisplayValue(&unit.payload.crush, t),
            .reverb => reverbDisplayValue(&unit.payload.reverb, t),
            .freq_shift => freqShiftDisplayValue(&unit.payload.freq_shift, t),
            // Everything else has no curve worth drawing: `showsEffectCurve`
            // keeps it out of this pane entirely, or its display is meters.
            else => t,
        };
        point.* = .{ plot.x + t * plot.w, plot.y + (1.0 - y) * plot.h };
    }
    var trace = graph.Trace.begin(draw_list, accent, plot.y + plot.h);
    for (points) |point| trace.to(point);
    trace.end();
}

const curve_intervals = 256;
const PlotAxes = struct { x_lo: []const u8, x_hi: []const u8 = "", y: []const u8 };

/// What the plot's two axes actually mean. Every curve used to be labelled
/// IN/OUT, which is only true of the level-domain ones - a delay's tail runs
/// across time, and a filter across frequency.
fn plotAxes(kind: ws.FxKind) PlotAxes {
    return switch (kind) {
        .filter, .amp, .crossover => .{ .x_lo = "20 Hz", .x_hi = "20 kHz", .y = "LEVEL" },
        // The dynamics units read dB across and dB up (see `dynInputDb`),
        // which is the shape every compressor plot is drawn in - a linear
        // amplitude axis buries the whole knee in its bottom eighth.
        .comp, .gate, .expander, .limiter => .{ .x_lo = "-60 dB", .x_hi = "+12 dB", .y = "OUT dB" },
        .delay, .reverb => .{ .x_lo = "TIME", .y = "LEVEL" },
        .chorus, .phaser, .flanger => .{ .x_lo = "TIME", .y = "OFFSET" },
        // A shifter maps frequency to frequency; IN/OUT reads as a level
        // transfer, which is the one thing it does not do.
        .freq_shift, .pitch_shift => .{ .x_lo = "IN FREQ", .y = "OUT FREQ" },
        else => .{ .x_lo = "IN", .y = "OUT" },
    };
}

fn showsEffectCurve(kind: ws.FxKind) bool {
    return switch (kind) {
        .sidechain, .utility, .stereo_width, .auto_pan, .mb_comp, .ott, .transient_shaper, .tape, .clap, .vst3 => false,
        else => true,
    };
}

fn filterDisplayValue(filter: anytype, t: f32) f32 {
    const freq = 20.0 * std.math.pow(f32, 1000.0, t);
    const db = filter.responseDb(freq);
    return std.math.clamp((db + 48.0) / 54.0, 0, 1);
}

/// The amp's own frequency response - coupling caps, tone stack, presence
/// and cabinet - rather than a transfer curve. Its clipping stages have no
/// curve worth plotting (a tanh is a tanh), while the four things MODEL and
/// the tone controls move are all visible here.
fn ampDisplayValue(amp: anytype, t: f32) f32 {
    const db = amp.responseDb(20.0 * std.math.pow(f32, 1000.0, t));
    // Wider window than the filter's: the tone stack's make-up puts the
    // passband above 0 dB and the cabinet takes 10 kHz far below it.
    return std.math.clamp((db + 48.0) / 60.0, 0, 1);
}

/// How many seconds of LFO the modulation units draw. Fixed, so RATE reads
/// as real cycles per second across all three of them - the old sketch took
/// its cycle count from the knob's normalized position, which made 5 Hz on
/// a phaser and 5 Hz on a chorus draw the same picture only by coincidence.
const mod_window_s: f32 = 2.0;

fn modDisplayValue(rate_hz: f32, depth: f32, t: f32) f32 {
    const cycles = std.math.clamp(rate_hz, 0.05, 5.0) * mod_window_s;
    const swing = 0.46 * std.math.clamp(depth, 0, 1);
    return 0.5 + @sin(t * std.math.pi * 2.0 * cycles) * swing;
}

/// The crusher's quantisation staircase at the bit depth actually set.
/// Sample-rate reduction is a time-domain effect and has no place on a
/// level transfer plot.
fn crushDisplayValue(crush: anytype, t: f32) f32 {
    const bits = std.math.clamp(@round(crush.bits), 1, 16);
    const steps = std.math.pow(f32, 2.0, bits - 1.0);
    return std.math.lerp(t, @round(t * steps) / steps, std.math.clamp(crush.mix, 0, 1));
}

/// A reverb tail across the same two-second window the delay draws: silence
/// through PREDELAY, then a decay whose length is ROOM, with the early
/// reflections IMPULSE adds in front of it. Predelay and the impulse switch
/// never reached the old sketch, which started every tail at time zero.
fn reverbDisplayValue(reverb: anytype, t: f32) f32 {
    const predelay_s = std.math.clamp(reverb.predelay_ms, 0, 250) / 1000.0;
    const pos = t * mod_window_s;
    if (pos < predelay_s) return 0;
    const age = pos - predelay_s;
    const room = std.math.clamp(reverb.room, 0, 0.98);
    const tail = @exp(-age * (0.8 + (1.0 - room) * 5.0)) * (0.7 + 0.2 * @sin(age * std.math.pi * 26.0));
    // Early reflections are discrete and land in the first ~120 ms; the
    // algorithmic tail behind them is unchanged.
    const early: f32 = if (reverb.impulse >= 0.5 and age < 0.12)
        0.3 * @exp(-@mod(age * 40.0, 1.0) * 6.0)
    else
        0;
    return std.math.clamp(tail + early, 0, 1);
}

/// A frequency shift is the identity line moved bodily up or down - not
/// tilted, which is what separates it from a transposition. Drawn against a
/// 20 kHz axis, so the full +-2 kHz range is a tenth of the pane.
fn freqShiftDisplayValue(shifter: anytype, t: f32) f32 {
    return std.math.clamp(t + std.math.clamp(shifter.shift_hz, -2000, 2000) / 20_000.0, 0, 1);
}
/// The crossover's own response: two split points, three band gains, and
/// whatever a solo has muted. It used to draw nothing at all - no curve and
/// no meters, so its display box held a one-line description of itself.
fn crossoverDisplayValue(xover: anytype, t: f32) f32 {
    const db = xover.responseDb(20.0 * std.math.pow(f32, 1000.0, t));
    // Band gains run -60..+24 dB, so the window is wider than the filter's.
    return std.math.clamp((db + 48.0) / 72.0, 0, 1);
}

/// The saturator's actual selected curve, run through the same shaping the
/// audio path uses. The generic tanh this used to draw looked the same for
/// all five shapes, so the one param that picks between them was invisible.
fn satDisplayValue(sat: anytype, t: f32) f32 {
    const x = t * 2.0 - 1.0;
    const wet = sat.transfer(x) * ws.types.dbToGain(std.math.clamp(sat.out_db, -24, 24));
    const y = std.math.lerp(x, wet, std.math.clamp(sat.mix, 0, 1));
    return std.math.clamp(0.5 + 0.5 * y, 0, 1);
}

/// The clipper's real curve: DRIVE into the selected knee against the
/// ceiling. The generic compressor knee it borrowed before read its "shape"
/// off the CEILING knob and never showed the ceiling itself.
fn clipperDisplayValue(clip: anytype, t: f32) f32 {
    return std.math.clamp(0.5 + 0.5 * clip.transfer(t * 2.0 - 1.0), 0, 1);
}
/// Dynamics units plot in dB across both axes, not in linear amplitude: at a
/// -18 dBFS threshold the entire knee sits in the bottom eighth of a linear
/// axis, which is exactly why these four used to draw an invented curve that
/// at least filled the pane.
///
/// The window runs past full scale because that is where a limiter works: a
/// -0.4 dB ceiling has nothing to show inside -60..0, where the curve is the
/// identity line right up to the last pixel.
const dyn_floor_db: f32 = -60.0;
const dyn_ceil_db: f32 = 12.0;

fn dynInputDb(t: f32) f32 {
    return dyn_floor_db + t * (dyn_ceil_db - dyn_floor_db);
}

fn dynOutput(in_db: f32, gain_db: f32) f32 {
    return std.math.clamp((in_db + gain_db - dyn_floor_db) / (dyn_ceil_db - dyn_floor_db), 0, 1);
}

/// The gate's static curve: everything under the threshold is pulled down
/// by RANGE, everything over it passes. The old drawing used a hardcoded
/// floor, so RANGE - the difference between a gate and a mute - never
/// showed. Hysteresis has no place on a static plot: it is a decision about
/// which way the level is moving, not a level-to-level mapping.
fn gateDisplayValue(gate: anytype, t: f32) f32 {
    const in_db = dynInputDb(t);
    const thresh_db = std.math.clamp(gate.threshold_db, -80.0, 0.0);
    const range_db = std.math.clamp(gate.range_db, gate_mod.mute_range_db, 0.0);
    return dynOutput(in_db, if (in_db < thresh_db) range_db else 0.0);
}

/// The expander's static curve, through the same `expansionDb` the audio
/// path uses - so RATIO, KNEE and RANGE are all visible, where the old
/// drawing read a flat scale factor off RATIO alone.
fn expanderDisplayValue(exp: anytype, t: f32) f32 {
    const in_db = dynInputDb(t);
    const under_db = std.math.clamp(exp.threshold_db, -80.0, 0.0) - in_db;
    return dynOutput(in_db, ws.dsp.expander.Expander.expansionDb(
        under_db,
        std.math.clamp(exp.ratio, 1.0, 20.0),
        std.math.clamp(exp.knee_db, 0.0, 24.0),
        std.math.clamp(exp.range_db, ws.dsp.expander.max_reduction_db, 0.0),
    ));
}

/// The compressor's static curve, through the same gain computer the audio
/// path calls - so RATIO, KNEE, MAKEUP and the up/down MODE are all in the
/// drawing. The generic knee it shared with four other units bent at a
/// fixed slope and could not show a soft knee or an upward mode at all.
fn compDisplayValue(comp: anytype, t: f32) f32 {
    const Comp = ws.dsp.Compressor;
    const in_db = dynInputDb(t);
    const over_db = in_db - std.math.clamp(comp.threshold_db, -60.0, 0.0);
    const ratio = std.math.clamp(comp.ratio, 1.0, 20.0);
    const knee_db = std.math.clamp(comp.knee_db, 0.0, 24.0);
    const gain_db = if (std.math.clamp(comp.mode, 0.0, 1.0) >= 0.5)
        Comp.upwardBoostDb(over_db, ratio, knee_db)
    else
        Comp.downwardReductionDb(over_db, ratio, knee_db);
    // Parallel compression blends amplitudes after wet-path makeup.
    const wet = ws.types.dbToGain(gain_db + std.math.clamp(comp.makeup_db, -24.0, 24.0));
    const gain = std.math.lerp(@as(f32, 1), wet, std.math.clamp(comp.mix, 0, 1));
    return dynOutput(in_db, ws.types.gainToDb(gain));
}

/// A limiter is its ceiling: everything above it lands on it. ALR moves the
/// release, not the curve, so it has nothing to draw here.
fn limiterDisplayValue(lim: anytype, t: f32) f32 {
    const in_db = dynInputDb(t);
    const ceiling_db = ws.types.gainToDb(std.math.clamp(lim.ceiling, 0.25, 1.0));
    return dynOutput(in_db, @min(0.0, ceiling_db - in_db));
}

/// Nominal echo levels before damping. Each point covers one column of
/// the two-second window so echoes between sample points stay visible.
fn delayDisplayValue(delay: anytype, t: f32) f32 {
    const min_time = 1.0 / @as(f32, @floatFromInt(delay.sample_rate));
    const time_s = std.math.clamp(delay.time_s, min_time, delay.max_time_s);
    const mix = std.math.clamp(delay.mix, 0, 1);
    const dry = if (t == 0) 1 - mix else 0;
    const half_step = 1.0 / @as(f32, curve_intervals);
    const first = @max(1, @ceil((t * 2 - half_step) / time_s));
    if (first * time_s >= t * 2 + half_step) return dry;
    // The first wet tap has not passed through the feedback path yet.
    const feedback = std.math.clamp(delay.feedback, 0.0, 0.95);
    return @max(dry, mix * std.math.pow(f32, feedback, first - 1));
}

/// A transposition is a straight line through frequency, and its slope is
/// the pitch ratio - `2^(semitones/12)`, not the shift knob's position on
/// its own scale, which drew a 24-semitone drop as a gentle 0.4x tilt.
fn pitchShiftDisplayValue(shift: anytype, t: f32) f32 {
    const semis = std.math.clamp(shift.semitones, -24.0, 24.0) +
        std.math.clamp(shift.cents, -100.0, 100.0) / 100.0;
    return std.math.clamp(t * std.math.pow(f32, 2.0, semis / 12.0), 0, 1);
}
/// One live readout. Every dynamics unit's display is some number of these,
/// built by `meterRows` and drawn by `drawMeterStack` - three helpers laying
/// their own rows out from a fraction of the pane height is what let a band
/// label land on top of the bar above it.
const MeterRow = struct {
    label: []const u8,
    /// 0..1 filled from the left, or -1..1 filled out from the centre when
    /// `bipolar`.
    value: f32,
    bipolar: bool = false,
    text: []const u8 = "",
};

const meter_row_h: f32 = 24;
const meter_bar_h: f32 = 12;

const DisplayLayout = struct {
    pad_y: f32,
    title_h: f32,
    meter_h: f32,
    row_h: f32,

    fn init(line: f32, rows: usize, compact: bool) DisplayLayout {
        const pad_y = if (compact) style.space_sm else display_pad;
        const row_h = @max(line, if (compact) @as(f32, 20) else meter_row_h);
        return .{
            .pad_y = pad_y,
            .title_h = line + 2 * pad_y,
            .meter_h = if (rows == 0) 0 else pad_y + @as(f32, @floatFromInt(rows)) * row_h,
            .row_h = row_h,
        };
    }
};

// Size once for the widest labels, independent of the current readings.
// In particular the LUFS suffix needs more room than a dB value.
fn meterSpan(box: Rect, label_w: f32, value_w: f32) [2]f32 {
    return .{ box.x + label_w + style.space_sm, box.x + box.w - value_w - style.space_sm };
}

fn drawMeterStack(draw_list: zgui.DrawList, box: Rect, rows: []const MeterRow, row_h: f32, accent: [4]f32) void {
    const lo, const hi = meterSpan(box, @max(textWidth("AUTO GAIN"), textWidth("GAIN RED.")), textWidth("−88.8 LUFS"));
    if (hi <= lo) return;
    const stack_h = @as(f32, @floatFromInt(rows.len - 1)) * row_h + meter_bar_h;
    const text_offset = (meter_bar_h - zgui.getTextLineHeight()) * 0.5;
    var y = box.y + @max(0, (box.h - stack_h) * 0.5);
    for (rows) |row| {
        draw_list.addText(.{ box.x, y + text_offset }, color(theme.fg2), "{s}", .{row.label});
        const from: f32 = if (row.bipolar) 0.5 else 0;
        const to = if (row.bipolar) 0.5 + 0.5 * std.math.clamp(row.value, -1, 1) else row.value;
        meters.bar(draw_list, lo, y, hi - lo, meter_bar_h, from, to, accent);
        if (row.bipolar) meters.centreTick(draw_list, lo, y, hi - lo, meter_bar_h);
        var buf: [32]u8 = undefined;
        const value = widgets.setNumber(&buf, row.text);
        draw_list.addText(.{ box.x + box.w - textWidth(value), y + text_offset }, color(theme.fg1), "{s}", .{value});
        y += row_h;
    }
}

fn meterRows(unit: *ws.FxUnit, rows: *[3]MeterRow, text: *[3][20]u8) []const MeterRow {
    switch (unit.payload) {
        .gate => |*gate| {
            rows[0] = .{ .label = "OPEN", .value = gate.gain, .text = fmtPercent(&text[0], gate.gain) };
            return rows[0..1];
        },
        .comp, .sidechain => |*comp| {
            const change = comp.gain_reduction_db;
            rows[0] = .{
                .label = if (change > 0) "GAIN UP" else "GAIN RED.",
                .value = @abs(change) / 24.0,
                .text = fmtDb(&text[0], change),
            };
            return rows[0..1];
        },
        .limiter => |*lim| {
            // Same dB-over-24 deflection the compressor's row uses: a bar off
            // the raw gain put -6dB of limiting at half scale next to -6dB of
            // compression at a quarter, under the same label.
            const reduction_db = 20.0 * std.math.log10(@max(lim.gain, 1e-4));
            rows[0] = .{ .label = "GAIN RED.", .value = -reduction_db / 24.0, .text = fmtDb(&text[0], reduction_db) };
            return rows[0..1];
        },
        .mb_comp => |*comp| return bandGainRows(rows, text, comp.gain_db),
        .ott => |*ott| return bandGainRows(rows, text, ott.mb.gain_db),
        .transient_shaper => |*shaper| {
            rows[0] = .{ .label = "GAIN", .value = shaper.applied_gain_db / gain_meter_scale, .bipolar = true, .text = fmtDb(&text[0], shaper.applied_gain_db) };
            return rows[0..1];
        },
        // Only while AUTOGAIN is on: the loudness meter is fed inside that
        // branch, so with it off there is nothing measured to show and the
        // pane falls back to the unit description.
        .utility => |*util| {
            if (util.autogain_on < 0.5) return rows[0..0];
            const lufs = util.loudness.shortTerm();
            rows[0] = .{ .label = "LUFS", .value = (lufs + 36.0) / 36.0, .text = fmtLufs(&text[0], lufs) };
            rows[1] = .{ .label = "AUTO GAIN", .value = util.autogain_db / gain_meter_scale, .bipolar = true, .text = fmtDb(&text[1], util.autogain_db) };
            return rows[0..2];
        },
        .stereo_width => |*width| {
            rows[0] = .{ .label = "CORR", .value = width.correlation, .bipolar = true, .text = fmtSigned(&text[0], width.correlation) };
            return rows[0..1];
        },
        .auto_pan => |*pan| {
            const gains = pan.gains();
            rows[0] = .{ .label = "LEFT", .value = gains[0], .text = fmtPercent(&text[0], gains[0]) };
            rows[1] = .{ .label = "RIGHT", .value = gains[1], .text = fmtPercent(&text[1], gains[1]) };
            return rows[0..2];
        },
        .tape => |*tape| {
            const wow = tape.lfo_wow.sine(0) * tape.wow_depth;
            rows[0] = .{ .label = "WOW", .value = wow, .bipolar = true, .text = fmtSigned(&text[0], wow) };
            return rows[0..1];
        },
        else => return rows[0..0],
    }
}

/// Full-scale deflection every bipolar dB meter here reads against: the
/// multiband upward stage's own 24dB range plus makeup, which OTT's fixed
/// tuning spends 9dB of. A 24dB scale pinned all three band bars the moment
/// the unit idled, and the transient shaper's own 12dB scale pinned on any
/// output trim past -12dB (its applied gain spans -36..+24).
const gain_meter_scale: f32 = 36.0;

fn bandGainRows(rows: *[3]MeterRow, text: *[3][20]u8, gains: [3]f32) []const MeterRow {
    const labels = [3][]const u8{ "LOW", "MID", "HIGH" };
    for (gains, labels, 0..) |gain, label, i| {
        rows[i] = .{ .label = label, .value = gain / gain_meter_scale, .bipolar = true, .text = fmtDb(&text[i], gain) };
    }
    return rows[0..3];
}

/// Zig's formatter has no forced-sign flag, and a bipolar readout that only
/// ever shows a sign when it is negative reads as an absolute value.
/// The loudness meter reads down to -120 LUFS on silence, which is not a
/// number worth printing under a bar that starts at -36.
fn fmtLufs(buf: []u8, lufs: f32) []const u8 {
    if (lufs <= -36.0) return "-inf";
    return std.fmt.bufPrint(buf, "{d:.1} LUFS", .{lufs}) catch "";
}

fn fmtDb(buf: []u8, db: f32) []const u8 {
    if (@abs(db) < 0.05) return "0.0 dB";
    return std.fmt.bufPrint(buf, "{s}{d:.1} dB", .{ if (db > 0) "+" else "", db }) catch "";
}

fn fmtSigned(buf: []u8, value: f32) []const u8 {
    if (@abs(value) < 0.005) return "0.00";
    return std.fmt.bufPrint(buf, "{s}{d:.2}", .{ if (value > 0) "+" else "", value }) catch "";
}

fn fmtPercent(buf: []u8, value: f32) []const u8 {
    return std.fmt.bufPrint(buf, "{d:.0}%", .{std.math.clamp(value, 0, 1) * 100}) catch "";
}

const param_row_gap = style.space_sm;

fn gridCeiling(rows: usize, gap: f32) f32 {
    if (rows == 0) return 0;
    const count: f32 = @floatFromInt(rows);
    return count * group_panel_max + (count - 1) * gap;
}

/// A grouped kind draws each `spectrum_ed.ParamGroup` as one titled panel
/// with its params as cells inside, and packs panels into rows by width. The
/// title line is what a panel costs over a bare row of cards.
const compact_panel_min: f32 = 116;
const group_panel_min: f32 = 132;
const group_panel_max: f32 = 152;

// Keep the card spacing steady when switching between one and three
// meters. Allow for the rule above the display and the spacer below it.
fn needsCompactGrid(room: f32, rows: usize, line: f32, spacing: f32) bool {
    const stack = DisplayLayout.init(line, 3, false);
    const cards = @as(f32, @floatFromInt(rows)) * (group_panel_min + spacing) - spacing;
    return room < cards + stack.title_h + stack.meter_h + 4 * spacing + style.space_xs;
}

const GroupRow = struct { first: usize, end: usize, cells: usize };
const GroupPlan = struct {
    rows: [8]GroupRow = undefined,
    len: usize = 0,

    fn slice(self: *const GroupPlan) []const GroupRow {
        return self.rows[0..self.len];
    }

    fn widest(self: *const GroupPlan) usize {
        var cells: usize = 0;
        for (self.slice()) |row| cells = @max(cells, row.cells);
        return cells;
    }
};

fn visibleInGroup(group: spectrum_ed.ParamGroup, count: usize) usize {
    var n: usize = 0;
    for (group.params) |id| n += @intFromBool(id < count);
    return n;
}

fn planGroups(k: ws.FxKind, count: usize, available: f32, knob_w: f32) GroupPlan {
    const groups = spectrum_ed.paramGroups(k);
    // Cells in a card share its two insets. Charging both to each knob
    // wraps the three multiband sections onto a third row at 960 px.
    const max_cells: usize = @intFromFloat(@max(1, @floor((available + param_row_gap) / (knob_w + style.space_sm))));
    // The fewest rows that fit, then the narrowest cap that still gives that
    // many, so the last row is not one panel stretched across the window.
    const widest = packGroups(groups, count, max_cells);
    var cap = max_cells;
    while (cap > 1) : (cap -= 1) {
        const tighter = packGroups(groups, count, cap - 1);
        if (tighter.len > widest.len or tighter.widest() > cap - 1) break;
    }
    return packGroups(groups, count, cap);
}

fn packGroups(groups: []const spectrum_ed.ParamGroup, count: usize, max_cells: usize) GroupPlan {
    var plan: GroupPlan = .{};
    var row: GroupRow = .{ .first = 0, .end = 0, .cells = 0 };
    for (groups, 0..) |group, gi| {
        const n = visibleInGroup(group, count);
        if (row.cells > 0 and row.cells + n > max_cells and plan.len < plan.rows.len - 1) {
            plan.rows[plan.len] = row;
            plan.len += 1;
            row = .{ .first = gi, .end = gi, .cells = 0 };
        }
        row.end = gi + 1;
        row.cells += n;
    }
    if (row.cells > 0) {
        plan.rows[plan.len] = row;
        plan.len += 1;
    }
    return plan;
}

fn drawGroupedGrid(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, plan: GroupPlan, count: usize, compact: bool) void {
    const groups = spectrum_ed.paramGroups(unit.kind());
    const rows = plan.slice();
    const gap: f32 = param_row_gap;
    const available_height = zgui.getContentRegionAvail()[1] - zgui.getStyle().item_spacing[1] * @as(f32, @floatFromInt(rows.len -| 1));
    const panel_h = std.math.clamp(
        available_height / @as(f32, @floatFromInt(@max(rows.len, 1))),
        if (compact) compact_panel_min else group_panel_min,
        group_panel_max,
    );
    for (rows) |row| {
        const available = zgui.getContentRegionAvail()[0];
        const panels: f32 = @floatFromInt(row.end - row.first);
        const cell_w = (available - gap * (panels - 1)) / @as(f32, @floatFromInt(row.cells));
        for (groups[row.first..row.end], row.first..) |group, gi| {
            const n = visibleInGroup(group, count);
            if (n == 0) continue;
            if (gi > row.first) zgui.sameLine(.{ .spacing = gap });
            var id_buf: [40]u8 = undefined;
            const id = std.fmt.bufPrintZ(&id_buf, "fx-group-{d}", .{gi}) catch continue;
            zgui.pushStyleVar2f(.{ .idx = .window_padding, .v = .{ style.space_sm, if (compact) style.space_xs else style.space_sm } });
            const panel_w = cell_w * @as(f32, @floatFromInt(n));
            if (widgets.beginCard(id, panel_w, panel_h)) {
                zgui.setCursorPosX(zgui.getCursorPosX() + style.space_xs);
                if (compact) zgui.pushStyleVar2f(.{ .idx = .item_spacing, .v = .{ style.space_sm, style.space_xs } });
                widgets.sectionTitle(group.title, kindAccent(unit.kind()));
                if (compact) zgui.popStyleVar(.{});
                drawGroupCells(app, target, unit, group, count, n);
            }
            widgets.endCard();
            zgui.popStyleVar(.{ .count = 1 });
        }
    }
}

fn drawGroupCells(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, group: spectrum_ed.ParamGroup, count: usize, n: usize) void {
    const area = zgui.getContentRegionAvail();
    const cell_w = area[0] / @as(f32, @floatFromInt(n));
    const spacing = widgets.cell_line_gap;
    const line = zgui.getTextLineHeight();
    const knob_diameter = std.math.clamp(area[1] - 2 * (line + spacing) - style.space_sm, 32, 52);
    const band = knob_diameter + spacing + line;
    var first = true;
    for (group.params) |index| {
        if (index >= count) continue;
        if (!first) zgui.sameLine(.{ .spacing = 0 });
        first = false;
        var id_buf: [40]u8 = undefined;
        const id = std.fmt.bufPrintZ(&id_buf, "fx-param-cell-{d}", .{index}) catch continue;
        const selected = app.core.fx_param == index;
        zgui.pushStyleColor4f(.{ .idx = .child_bg, .c = .{ 0, 0, 0, 0 } });
        scroll.noteFocusRow(selected, zgui.getCursorScreenPos()[1], area[1]);
        if (zgui.beginChild(id, .{ .w = cell_w, .h = area[1], .window_flags = .{ .no_scrollbar = true } })) {
            zgui.setCursorPosY(@max(0, (area[1] - (band + spacing + line)) * 0.5));
            widgets.pushCellSpacing();
            drawParam(app, target, unit, index, knob_diameter, .{ .w = zgui.getContentRegionAvail()[0], .band = band });
            zgui.popStyleVar(.{});
        }
        zgui.endChild();
        zgui.popStyleColor(.{ .count = 1 });
    }
}

fn pluginGrid(count: usize, width: f32, knob_w: f32) spectrum_ed.ParamGrid {
    const fit: usize = @intFromFloat(@max(1, @floor((width + param_row_gap) / (knob_w + style.space_md + param_row_gap))));
    const grid = spectrum_ed.paramGrid(count, fit);
    if (grid.rows <= 1) return grid;
    // Keep the sequential order but avoid a lone knob on the final row.
    return spectrum_ed.paramGrid(count, (count + grid.rows - 1) / grid.rows);
}

const PluginCursor = struct { slot: usize, param: usize, max_scroll: f32 };
var last_plugin_cursor: ?PluginCursor = null;

fn drawPluginGrid(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, count: usize) void {
    if (count == 0) {
        zgui.textDisabled("This plug-in has no parameters.", .{});
        return;
    }
    // Keep the chain and the effect actions in reach for plug-ins with
    // many rows. Follow the cursor on navigation, allow manual scrolling
    // while it stays on the same control.
    const visible = zgui.beginChild("fx-plugin-scroll", .{});
    defer zgui.endChild();
    if (!visible) return;
    const cursor = PluginCursor{ .slot = app.core.fx_focus, .param = app.core.fx_param, .max_scroll = zgui.getScrollMaxY() };
    const follow = zgui.isWindowAppearing() or last_plugin_cursor == null or !std.meta.eql(cursor, last_plugin_cursor.?);
    last_plugin_cursor = cursor;
    zgui.pushStyleVar2f(.{ .idx = .window_padding, .v = .{ style.space_sm, style.space_sm } });
    defer zgui.popStyleVar(.{});
    defer if (follow) scroll.scrollFocusIntoView() else scroll.clearFocusRow();
    const first = zgui.getCursorScreenPos()[1];
    const open = widgets.beginCard("fx-plugin-params", 0, 0);
    defer widgets.endCard();
    if (!open) return;
    widgets.sectionTitle("Parameters", kindAccent(unit.kind()));
    const available = zgui.getContentRegionAvail()[0];
    const grid = pluginGrid(count, available, widgets.knobCellW());
    const width = @floor((available + param_row_gap) / @as(f32, @floatFromInt(grid.columns))) - param_row_gap;
    const diameter: f32 = if (grid.rows <= 2) 52 else 36;
    const band = diameter + widgets.cell_line_gap + zgui.getTextLineHeight();
    const cell_h = band + 2 * widgets.cell_line_gap + zgui.getTextLineHeight();
    var size: [2]f32 = .{ width, cell_h };
    for (0..count) |index| {
        if (index % grid.columns != 0) zgui.sameLine(.{ .spacing = param_row_gap });
        const top = zgui.getCursorScreenPos()[1];
        // Don't query the plug-in for rows outside the viewport. The dummy
        // still gives keyboard navigation the row's full scroll target.
        if (zgui.isRectVisible(&size)) {
            drawParam(app, target, unit, index, diameter, .{ .w = width, .band = band });
        } else zgui.dummy(.{ .w = width, .h = cell_h });
        const row_top = if (index < grid.columns) first else top;
        scroll.noteFocusRow(app.core.fx_param == index, row_top, top + cell_h - row_top);
    }
}

fn textWidth(s: []const u8) f32 {
    return zgui.calcTextSize(s, .{})[0];
}

// Keep both the family name and the distinguishing suffix such as a
// channel number. A cell caption has a 64-byte limit of its own.
fn fitLabel(text: []const u8, width: f32, buf: []u8, measure: *const fn ([]const u8) f32) []const u8 {
    if (text.len <= buf.len and measure(text) <= width) return text;
    const dots = "…";
    const room = width - measure(dots);
    if (room < 0 or buf.len < dots.len) return "";
    var tail = text.len;
    while (tail > 0) {
        var prev = tail - 1;
        while (prev > 0 and text[prev] & 0xc0 == 0x80) prev -= 1;
        if (text.len - prev > (buf.len - dots.len) / 2 or measure(text[prev..]) > 0.4 * room) break;
        tail = prev;
    }
    const suffix = text[tail..];
    const head_room = room - measure(suffix);
    var head = completeUtf8Prefix(text[0..@min(tail, buf.len - suffix.len - dots.len)]);
    while (head.len > 0 and measure(head) > head_room) head = completeUtf8Prefix(head[0 .. head.len - 1]);
    return std.fmt.bufPrint(buf, "{s}" ++ dots ++ "{s}", .{ head, suffix }) catch unreachable;
}

fn fullLabel(name: []const u8) void {
    if (!zgui.isItemHovered(.{ .for_tooltip = true })) return;
    _ = zgui.beginTooltip();
    zgui.pushTextWrapPos(30 * zgui.getFontSize());
    zgui.textUnformatted(name);
    zgui.popTextWrapPos();
    zgui.endTooltip();
}

/// A grouped cell stacks its control over its value and name, all centred
/// in `w`; `band` is the height above the name line, so a switch or list
/// box centres where a knob and its value sit and every name in a row lines
/// up.
const Stacked = struct { w: f32, band: f32 };

// The terminal's compact readouts conflate several units and round a
// fast attack down to zero. Keep the extra precision local to the dial.
fn panelReadout(buf: []u8, kind: ws.FxKind, index: usize, value: f32) ?[]const u8 {
    const attack = switch (kind) {
        .gate => index == 1,
        .comp => index == 2,
        .mb_comp => index == ws.dsp.fx_params.mb_attack,
        else => false,
    };
    if (attack and value != @round(value)) return std.fmt.bufPrint(buf, "{d:.1}ms", .{value}) catch null;
    switch (kind) {
        .gate, .expander, .comp => {
            const lp: usize = if (kind == .comp) 11 else 8;
            if (index != lp and index != lp - 1) return null;
            if (value < ws.dsp.detector.min_filter_hz or (index == lp and value >= 20_000)) return "off";
            return std.fmt.bufPrint(buf, "{d:.0}Hz", .{value}) catch null;
        },
        .pitch_shift => if (index == 2) return std.fmt.bufPrint(buf, "{s}{d:.0}st", .{ if (value >= 0) "+" else "", value }) catch null,
        .utility => if (index == 10) return std.fmt.bufPrint(buf, "{d:.1} LUFS", .{value}) catch null,
        else => {},
    }
    return null;
}

// A 500 ms range can still start at 0.1 ms. The popup must be able to
// show that lower bound when the user double-clicks the dial.
fn entryFormat(range: [2]f32) [:0]const u8 {
    return if (range[1] >= 100 and range[0] == @round(range[0])) "%.0f" else "%.2f";
}

fn drawParam(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, index: usize, knob_diameter: f32, cell: Stacked) void {
    const disabled = spectrum_ed.paramDisabled(&unit.payload, index);
    zgui.beginDisabled(.{ .disabled = disabled });
    defer zgui.endDisabled();
    if (spectrum_ed.paramToggleNames(unit.kind(), index)) |names| {
        drawParamToggle(app, target, unit, index, names, cell);
        return;
    }
    if (spectrum_ed.isListParam(unit.kind(), index)) {
        drawStackedList(app, target, unit, index, cell);
        return;
    }
    var value = spectrum_ed.getParam(&unit.payload, index);
    const range = spectrum_ed.paramRange(&app.core, &unit.payload, index);
    var value_buf: [32]u8 = undefined;
    const display = panelReadout(&value_buf, unit.kind(), index, value) orelse spectrum_ed.formatValue(&app.core, &value_buf, &unit.payload, index);
    var name_buf: [512]u8 = undefined;
    const name = completeUtf8Prefix(spectrum_ed.formatParamName(&name_buf, &unit.payload, index));
    var label_buf: [40]u8 = undefined;
    const label = std.fmt.bufPrintZ(&label_buf, "##gui-fx-{d}", .{index}) catch return;
    const focused = app.core.fx_param == index;
    const knob_args: widgets.Knob = .{
        .v = &value,
        .min = range[0],
        .max = range[1],
        .cfmt = entryFormat(range),
        .display = display,
        .accent = kindAccent(unit.kind()),
        .focused = focused,
        .diameter = knob_diameter,
        .logarithmic = perceptualParam(name, range),
    };
    var lower_buf: [512]u8 = undefined;
    var short_buf: [64]u8 = undefined;
    const caption = switch (unit.kind()) {
        .clap, .vst3 => fitLabel(std.ascii.lowerString(&lower_buf, name), cell.w, &short_buf, &textWidth),
        else => name,
    };
    const result = widgets.stackedKnob(caption, label, knob_args, cell.w, nameInk(app, unit, index, focused, knob_args.accent));
    if (caption.ptr == short_buf[0..].ptr) fullLabel(name);
    applyParamResult(app, target, unit, index, value, result);
}

// The shared status string only has space for nine bytes of the name.
// In the panel use the whole source cell, keeping the route number first.
const Source = struct {
    name: []const u8,
    slot: usize,
    bus: bool = false,

    fn label(self: Source, buf: []u8) []const u8 {
        const prefix = std.fmt.bufPrint(buf, "{s}{d}:", .{ if (self.bus) "bus " else "", self.slot + 1 }) catch return "";
        const name = completeUtf8Prefix(self.name[0..@min(self.name.len, buf.len - prefix.len)]);
        @memcpy(buf[prefix.len..][0..name.len], name);
        return buf[0 .. prefix.len + name.len];
    }
};

fn sidechainSource(session: anytype, unit: *const ws.FxUnit, index: usize) ?Source {
    if (unit.kind() != .sidechain) return null;
    const source = unit.payload.sidechain.sidechain_source orelse return null;
    const slot = source.track;
    if (index == ws.dsp.fx_params.sidechain_pad_idx) {
        const pad = source.pad orelse return null;
        if (source.is_group or slot >= session.racks.items.len) return null;
        return switch (session.racks.items[slot].instrument) {
            .drum_machine => |*dm| .{ .name = dm.padName(pad), .slot = pad },
            else => null,
        };
    }
    if (index != ws.dsp.fx_params.sidechain_idx) return null;
    if (source.is_group) {
        if (slot >= session.groups.len) return null;
        const group = session.groups[slot] orelse return null;
        return .{ .name = group.name, .slot = slot, .bus = true };
    }
    const tracks = session.project.tracks.items;
    if (slot >= tracks.len) return null;
    return .{ .name = tracks[slot].name, .slot = slot };
}

fn drawStackedList(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, index: usize, cell: Stacked) void {
    var name_buf: [64]u8 = undefined;
    const name = spectrum_ed.formatParamName(&name_buf, &unit.payload, index);
    var id_buf: [40]u8 = undefined;
    const id = std.fmt.bufPrintZ(&id_buf, "##gui-fx-list-{d}", .{index}) catch return;
    const source = sidechainSource(&app.core.session, unit, index);
    var value_buf: [512]u8 = undefined;
    const value_text = if (source) |s| s.label(&value_buf) else spectrum_ed.formatValue(&app.core, &value_buf, &unit.payload, index);
    const focused = app.core.fx_param == index;
    const accent = kindAccent(unit.kind());
    // Keep both arrows in place while stepping through names of different
    // lengths. Source and pad get the whole cell, shorter lists match a switch.
    const arrow_space = 2 * style.space_md;
    const box_w = if (unit.kind() == .sidechain) cell.w - style.space_sm else @min(cell.w - style.space_sm, 112);
    var short_buf: [512]u8 = undefined;
    const display = if (source != null) fitLabel(value_text, box_w - arrow_space, &short_buf, &textWidth) else value_text;
    zgui.setCursorPosX(zgui.getCursorPosX() + (cell.w - box_w) * 0.5);
    zgui.beginGroup();
    const delta = widgets.stepperBox(id, display, accent, focused, box_w, cell.band);
    zgui.endGroup();
    if (source) |s| {
        if (display.ptr != value_text.ptr) fullLabel(s.name);
    }
    widgets.cellName(name, nameInk(app, unit, index, focused, accent), cell.w);
    if (delta != 0) {
        const range = spectrum_ed.paramRange(&app.core, &unit.payload, index);
        const value = std.math.clamp(@round(spectrum_ed.getParam(&unit.payload, index)) + @as(f32, @floatFromInt(delta)), range[0], range[1]);
        applyParamResult(app, target, unit, index, value, .{ .changed = true, .modifier_changed = false, .reset = false, .activated = false, .hot = true });
    }
}

/// Param defaults per kind, read once from a fresh payload: a fresh delay or
/// reverb allocates its buffers, too much to repeat every frame.
const max_cached_params = 32;
var default_cache = std.EnumArray(ws.FxKind, ?[max_cached_params]f32).initFill(null);

/// A name sits in fg2 until its param leaves the default, then lifts to
/// fg1, so a panel shows which params were touched.
fn nameInk(app: anytype, unit: *ws.FxUnit, index: usize, focused: bool, accent: [4]f32) [4]f32 {
    if (focused) return accent;
    return if (paramModified(app, unit, index)) theme.fg1 else theme.fg2;
}

fn paramModified(app: anytype, unit: *ws.FxUnit, index: usize) bool {
    const k = unit.kind();
    if (k == .clap or k == .vst3 or index >= max_cached_params) return false;
    const defaults = default_cache.getPtr(k);
    if (defaults.* == null) {
        var fresh = ws.Fx.initPayload(app.core.allocator, k, app.core.session.project.sample_rate) catch return false;
        defer fresh.deinit(app.core.allocator);
        var values: [max_cached_params]f32 = @splat(0);
        for (0..@min(spectrum_ed.paramCount(k), max_cached_params)) |i| values[i] = spectrum_ed.getParam(&fresh, i);
        defaults.* = values;
    }
    return @abs(spectrum_ed.getParam(&unit.payload, index) - defaults.*.?[index]) > 1e-4;
}

fn perceptualParam(name: []const u8, range: [2]f32) bool {
    if (!(range[0] > 0 and range[1] > range[0])) return false;
    inline for (.{ "attack", "release", "time", "rate", "cutoff", "freq", " q" }) |part| {
        if (std.mem.indexOf(u8, name, part) != null) return true;
    }
    return std.mem.eql(u8, name, "q");
}

fn drawParamToggle(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, index: usize, names: [2][]const u8, cell: Stacked) void {
    const value = spectrum_ed.getParam(&unit.payload, index);
    const chosen: usize = @intFromBool(value >= 0.5);
    const focused = app.core.fx_param == index;
    const accent = kindAccent(unit.kind());
    // As wide as a list's stepper box, so the two read alike in a grid.
    const pair_w: f32 = @min(cell.w - 8, 112);
    const cell_origin = zgui.getCursorScreenPos();
    const room = cell.w - pair_w;
    if (room > 0) zgui.setCursorPosX(zgui.getCursorPosX() + room * 0.5);

    var btn_buf: [40]u8 = undefined;
    const btn_id = std.fmt.bufPrintZ(&btn_buf, "##gui-fx-switch-{d}", .{index}) catch return;
    zgui.beginGroup();
    const picked = widgets.segmentedBox(btn_id, &names, chosen, accent, focused, pair_w, cell.band);
    zgui.endGroup();
    if (picked) |i| {
        history.noteFxNudge(&app.core, target, app.core.fx_focus, index);
        spectrum_ed.setParam(&app.core, &unit.payload, index, if (i == 1) 1.0 else 0.0);
        app.core.fx_param = index;
        app.core.dirty = true;
        syncChain(app, target);
    }
    var name_buf: [64]u8 = undefined;
    const name = spectrum_ed.formatParamName(&name_buf, &unit.payload, index);
    zgui.setCursorScreenPos(cell_origin);
    zgui.dummy(.{ .w = cell.w, .h = cell.band });
    widgets.cellName(name, nameInk(app, unit, index, focused, accent), cell.w);
}

fn applyParamResult(app: anytype, target: spectrum_ed.EqTarget, unit: *ws.FxUnit, index: usize, value: f32, result: widgets.KnobResult) void {
    if (result.changed) {
        history.noteFxNudge(&app.core, target, app.core.fx_focus, index);
        spectrum_ed.stepParam(&app.core, &unit.payload, index, value);
        app.core.fx_param = index;
        app.core.dirty = true;
        syncChain(app, target);
    }
    if (result.activated) app.core.fx_param = index;
    if (result.reset) {
        app.core.fx_param = index;
        spectrum_ed.resetMouseParam(&app.core, target);
    }
}

pub fn syncChain(app: anytype, target: spectrum_ed.EqTarget) void {
    switch (target) {
        .track => if (app.core.eq_track < app.core.session.racks.items.len) {
            const rack = app.core.session.racks.items[app.core.eq_track];
            app.core.session.syncTrackChain(app.core.eq_track, rack);
        },
        .master => app.core.session.syncMasterChain(),
        .group => app.core.session.syncGroupChain(app.core.eq_group),
    }
}

fn drawEmptyState(app: anytype, target: spectrum_ed.EqTarget) void {
    fx_eq.ensureEqAnalyzer(app, target, null);
    drawBusMonitor(app, target);
    zgui.spacing();
    const below_top = zgui.getCursorPosY();
    if (widgets.emptyState(.{
        .id = "empty-fx-chain",
        // Worded like the TUI's empty chain (tui/views/spectrum.zig).
        .title = "EMPTY CHAIN",
        .explanation = "IN feeds OUT unchanged. Try EQ, Compressor, or Reverb.",
        .shortcut = "a",
        .action = "Add effect",
        .accent = targetAccent(target),
    })) spectrum_ed.openPicker(&app.core, target);
    // The empty-state card is one fixed size whatever the bus is.
    monitor_fit.settle(below_top, 0);
}

fn drawBusMonitor(app: anytype, target: spectrum_ed.EqTarget) void {
    const available = zgui.getContentRegionAvail();
    const height = monitor_fit.height(120);
    const origin = zgui.getCursorScreenPos();
    _ = zgui.invisibleButton("empty-chain-monitor", .{ .w = available[0], .h = height });
    const draw_list = zgui.getWindowDrawList();
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + available[0], origin[1] + height }, .col = color(theme.bg0), .rounding = style.panel_rounding });
    draw_list.addText(.{ origin[0] + 12, origin[1] + 10 }, color(theme.fg2), "{s}", .{targetMonitorLabel(target)});

    for (1..6) |i| {
        const x = origin[0] + available[0] * @as(f32, @floatFromInt(i)) / 6;
        draw_list.addLine(.{ .p1 = .{ x, origin[1] + 36 }, .p2 = .{ x, origin[1] + height - 28 }, .col = color(theme.line_soft), .thickness = 1 });
    }
    for (1..4) |i| {
        const y = origin[1] + 36 + (height - 64) * @as(f32, @floatFromInt(i)) / 4;
        draw_list.addLine(.{ .p1 = .{ origin[0], y }, .p2 = .{ origin[0] + available[0], y }, .col = color(theme.line_soft), .thickness = 1 });
    }

    const snap = switch (target) {
        .track => app.core.session.engine.trackSpectrumSnapshot(app.core.eq_track),
        .master => app.core.session.engine.masterSpectrumSnapshot(),
        .group => app.core.session.engine.groupSpectrumSnapshot(app.core.eq_group),
    };
    const playing = app.core.session.engine.uiSnapshot().playing;
    if (snap) |spectrum| {
        var points: [spectrum.bins.len][2]f32 = undefined;
        for (spectrum.bins, 0..) |db, i| {
            const x = origin[0] + available[0] * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(spectrum.bins.len - 1));
            const norm = std.math.clamp((db + 90) / 90, 0, 1);
            points[i] = .{ x, origin[1] + 36 + (height - 64) * (1 - norm) };
        }
        var trace = graph.Trace.begin(draw_list, targetAccent(target), origin[1] + height - 28);
        for (points) |point| trace.to(point);
        trace.end();
    }
    if (!playing or snap == null) {
        const message = "Play the transport to monitor audio";
        const text_size = zgui.calcTextSize(message, .{});
        draw_list.addText(.{
            origin[0] + (available[0] - text_size[0]) * 0.5,
            origin[1] + height * 0.5 - text_size[1] * 0.5,
        }, color(theme.fg3), "{s}", .{message});
    }
    draw_list.addText(.{ origin[0] + 12, origin[1] + height - 24 }, color(theme.fg3), "20 Hz", .{});
    draw_list.addText(.{ origin[0] + available[0] - 52, origin[1] + height - 24 }, color(theme.fg3), "20 kHz", .{});
}

fn targetMonitorLabel(target: spectrum_ed.EqTarget) []const u8 {
    return switch (target) {
        .track => "TRACK SPECTRUM",
        .master => "MASTER SPECTRUM",
        .group => "GROUP SPECTRUM",
    };
}

test "effect chain fits whole slots and follows focus at either end" {
    try std.testing.expectEqual(@as(usize, 0), ChainLayout.init(830, 25, 0, 0).visible);
    const nine = ChainLayout.init(830, 25, 38, 9);
    try std.testing.expectEqual(@as(usize, 9), nine.visible);
    try std.testing.expect(nine.pitch * 9 <= 830);
    for ([_]f32{ 830, 1310 }) |room| {
        const full = ChainLayout.init(room, 25, 38, ws.Fx.max_units);
        try std.testing.expect(full.pitch >= 25 + slot_text_x + 38 + style.space_sm);
        try std.testing.expect(full.pitch * @as(f32, @floatFromInt(full.visible)) <= room);
        const end = full.scrollTo(ws.Fx.max_units - 1, 0);
        try std.testing.expectEqual(@as(f32, @floatFromInt(ws.Fx.max_units - full.visible)) * full.pitch, end);
        try std.testing.expectEqual(end, full.scrollTo(ws.Fx.max_units - 2, end));
        try std.testing.expectEqual(@as(f32, 0), full.scrollTo(0, end));
    }
}

test "filter display follows selected response mode" {
    var payload = ws.FxPayload{ .filter = .{ .sample_rate = 48_000, .cutoff_hz = 1000 } };
    payload.filter.mode = 0;
    try std.testing.expect(filterDisplayValue(&payload.filter, 0.1) > filterDisplayValue(&payload.filter, 0.9));
    payload.filter.mode = 1;
    try std.testing.expect(filterDisplayValue(&payload.filter, 0.1) < filterDisplayValue(&payload.filter, 0.9));
    payload.filter.mode = 2;
    try std.testing.expect(filterDisplayValue(&payload.filter, 0.5) > filterDisplayValue(&payload.filter, 0.1));
}

test "effect display uses truthful curve types" {
    try std.testing.expect(!showsEffectCurve(.sidechain));
    try std.testing.expect(!showsEffectCurve(.mb_comp));
    try std.testing.expect(!showsEffectCurve(.tape));
    try std.testing.expect(showsEffectCurve(.sat));
    // 3-bit crush: 2^2 = 4 steps, so 0.3 lands on 0.25.
    var crush = ws.dsp.Crusher{ .bits = 3 };
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), crushDisplayValue(&crush, 0.3), 1e-6);
}

test "dial entry can show a fractional minimum even on a wide range" {
    try std.testing.expectEqualStrings("%.2f", entryFormat(.{ 0.1, 500 }));
    try std.testing.expectEqualStrings("%.2f", entryFormat(.{ 0, 1 }));
    try std.testing.expectEqualStrings("%.0f", entryFormat(.{ 20, 20000 }));
}

test "effect panels use the detector, formant and loudness units and retain fast attacks" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1500Hz", panelReadout(&buf, .gate, 7, 1500).?);
    try std.testing.expectEqualStrings("18000Hz", panelReadout(&buf, .gate, 8, 18000).?);
    try std.testing.expectEqualStrings("off", panelReadout(&buf, .gate, 7, 19).?);
    try std.testing.expectEqualStrings("20Hz", panelReadout(&buf, .comp, 10, 20).?);
    try std.testing.expectEqualStrings("off", panelReadout(&buf, .expander, 8, 20_000).?);
    try std.testing.expectEqualStrings("+12st", panelReadout(&buf, .pitch_shift, 2, 12).?);
    try std.testing.expectEqualStrings("-12st", panelReadout(&buf, .pitch_shift, 2, -12).?);
    try std.testing.expectEqualStrings("-22.0 LUFS", panelReadout(&buf, .utility, 10, -22).?);
    try std.testing.expectEqualStrings("0.1ms", panelReadout(&buf, .gate, 1, 0.1).?);
    try std.testing.expectEqualStrings("0.1ms", panelReadout(&buf, .comp, 2, 0.1).?);
    try std.testing.expectEqualStrings("0.1ms", panelReadout(&buf, .mb_comp, ws.dsp.fx_params.mb_attack, 0.1).?);
    try std.testing.expect(panelReadout(&buf, .gate, 2, 100) == null);
}

test "sidechain labels show the route and keep whole characters" {
    var buf: [64]u8 = undefined;
    const track = Source{ .name = "Música e percussioni", .slot = 124 };
    try std.testing.expectEqualStrings("125:Música e percussioni", track.label(&buf));
    try std.testing.expectEqualStrings("125:M", track.label(buf[0..6]));
    const group = Source{ .name = "Drums", .slot = 2, .bus = true };
    try std.testing.expectEqualStrings("bus 3:Drums", group.label(&buf));
    const pad = Source{ .name = "kick", .slot = 0 };
    try std.testing.expectEqualStrings("1:kick", pad.label(&buf));
}

test "plugin grid keeps sixteen controls in two rows and balances partial rows" {
    const room = 960 - 2 * style.space_md - 2 * style.space_sm;
    const cell = 17 * 5.2;
    try std.testing.expectEqual(@as(usize, 0), pluginGrid(0, room, cell).rows);
    try std.testing.expectEqual(@as(usize, 2), pluginGrid(16, room, cell).rows);
    try std.testing.expectEqual(@as(usize, 5), pluginGrid(9, room, cell).columns);
    const many = pluginGrid(64, room, cell);
    try std.testing.expectEqual(@as(?usize, 63), many.index(many.rows - 1, many.columns - 1));
}

test "short effect labels keep UTF-8 boundaries and the identifying suffix" {
    const measure = struct {
        fn width(text: []const u8) f32 {
            return @floatFromInt(std.unicode.utf8CountCodepoints(text) catch unreachable);
        }
    }.width;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("gain", fitLabel("gain", 4, &buf, &measure));
    try std.testing.expectEqualStrings("Música… 24", fitLabel("Música channel 24", 10, &buf, &measure));
    try std.testing.expectEqualStrings("…", fitLabel("long", 1, &buf, &measure));
    try std.testing.expectEqualStrings("", fitLabel("long", 0, &buf, &measure));
    const small = fitLabel("ññññññññéé", 11, buf[0..11], &measure);
    try std.testing.expect(std.unicode.utf8ValidateSlice(small));
    try std.testing.expect(std.mem.endsWith(u8, small, "éé"));
}

test "effect panels keep three meters and two rows above the 600 px status bar" {
    try std.testing.expect(needsCompactGrid(373, 2, 17, 8));
    try std.testing.expect(!needsCompactGrid(473, 2, 17, 8));
    // The full chain also takes a 12 px horizontal scrollbar.
    const space = 600 - 76 - 34 - 2 * style.space_md - (slot_h + 12 + 16) - (25 + 2 * style.space_sm);
    for (0..4) |n| {
        const display = DisplayLayout.init(17, n, true);
        try std.testing.expect(display.title_h + display.meter_h + 2 * (compact_panel_min + style.space_sm) <= space);
        if (n != 0) try std.testing.expect(display.meter_h >= @as(f32, @floatFromInt(n)) * 17 + display.pad_y);
    }
}

test "effect panels wrap into even rows" {
    const width = 960 - 2 * style.space_md;
    const cell = 17 * 5.2;
    try std.testing.expectEqual(@as(usize, 1), planGroups(.gate, 9, width, cell).len);
    try std.testing.expectEqual(@as(usize, 1), planGroups(.expander, 9, width, cell).len);
    try std.testing.expectEqual(@as(usize, 2), planGroups(.mb_comp, 16, width, cell).len);
    const groups = spectrum_ed.paramGroups(.mb_comp);
    try std.testing.expectEqual(@as(usize, 2), packGroups(groups, 16, 13).len);
    try std.testing.expectEqual(@as(usize, 2), packGroups(groups, 16, 9).len);
    try std.testing.expectEqual(@as(usize, 9), packGroups(groups, 16, 9).widest());
}

test "effect plot follows measured small-signal filter response" {
    const cases = [_]struct { mode: f32, q: f32, mix: f32, drive: f32, hz: u32, cutoff: f32 = 1000 }{
        .{ .mode = 0, .q = 0.1, .mix = 1, .drive = 0, .hz = 1000 },
        .{ .mode = 1, .q = 1.4, .mix = 0.5, .drive = 0, .hz = 500 },
        .{ .mode = 2, .q = 0.7, .mix = 1, .drive = 6, .hz = 2000 },
        .{ .mode = 0, .q = 0.7, .mix = 0, .drive = 12, .hz = 8000 },
        .{ .mode = 0, .q = 0.1, .mix = 1, .drive = 0, .hz = 8000, .cutoff = 8000 },
    };
    for (cases) |case| {
        var filter = ws.dsp.Filter.init(48_000);
        filter.mode = case.mode;
        filter.resonance = case.q;
        filter.cutoff_hz = case.cutoff;
        filter.mix = case.mix;
        filter.drive_db = case.drive;
        const period = 48_000 / case.hz;
        var tone: [96 * 2]ws.types.Sample = undefined;
        for (0..96) |i| {
            const x = 1e-4 * @sin(2 * std.math.pi * @as(f32, @floatFromInt(i % period)) / @as(f32, @floatFromInt(period)));
            tone[2 * i] = x;
            tone[2 * i + 1] = x;
        }
        var wet = tone;
        for (0..50) |_| {
            wet = tone;
            filter.processBlock(&wet);
        }
        var power: f32 = 0;
        for (wet) |s| power += s * s;
        const measured_db = 10 * @log10(power / (96 * 1e-8));
        const t = @log10(@as(f32, @floatFromInt(case.hz)) / 20) / 3;
        const shown_db = filterDisplayValue(&filter, t) * 54 - 48;
        try std.testing.expectApproxEqAbs(measured_db, shown_db, 0.02);
    }
}

test "effect plot shows the compressor mix heard after attack and makeup" {
    for ([_]f32{ 0, 0.5, 1 }) |mix| {
        var comp = ws.dsp.Compressor.init(48_000);
        comp.attack_ms = 0.1;
        comp.threshold_db = -24;
        comp.makeup_db = 3;
        comp.mix = mix;
        var tone = [_]ws.types.Sample{0.5} ** 1024;
        comp.processBlock(&tone);
        const t = dynOutput(ws.types.gainToDb(0.5), 0);
        const actual = dynInputDb(compDisplayValue(&comp, t));
        try std.testing.expectApproxEqAbs(ws.types.gainToDb(tone[1023]), actual, 0.01);
    }
}

test "effect plot shows the bitcrusher blend at each mix" {
    for ([_]f32{ 0, 0.5, 1 }) |mix| {
        var crusher = ws.dsp.Crusher{ .bits = 3, .downsample = 1, .mix = mix };
        var pair = [_]ws.types.Sample{ 0.3, 0.3 };
        crusher.processBlock(&pair);
        try std.testing.expectApproxEqAbs(pair[0], crushDisplayValue(&crusher, 0.3), 1e-6);
    }
}

test "effect plot shows saturation at the selected mix and trim" {
    for ([_]f32{ 0, 0.5, 1 }) |mix| {
        var sat = ws.dsp.Saturator{ .drive_db = 12, .out_db = -3, .mix = mix };
        var buf = [_]ws.types.Sample{0.25} ** 512;
        sat.processBlock(&buf);
        try std.testing.expectApproxEqAbs(buf[511], 2 * satDisplayValue(&sat, 0.625) - 1, 0.001);
    }
}

test "effect plot places the dry hit and first delay echo separately" {
    var delay = try ws.dsp.StereoDelay.init(std.testing.allocator, 1000, 2);
    defer delay.deinit(std.testing.allocator);
    delay.time_s = 0.5;
    for ([_]f32{ 1, 0.5, 0 }) |mix| {
        for ([_]f32{ 0, 0.5 }) |feedback| {
            delay.reset();
            delay.mix = mix;
            delay.feedback = feedback;
            var buf = [_]ws.types.Sample{0} ** 4002;
            buf[0] = 1;
            delay.processBlock(&buf);
            for (0..5) |i| {
                const t = @as(f32, @floatFromInt(i)) / 4;
                try std.testing.expectApproxEqAbs(buf[1000 * i], delayDisplayValue(&delay, t), 1e-5);
            }
        }
    }
}

test "effect plot shows a stationary tap at zero modulation depth" {
    for ([_]f32{ 0, 0.125, 0.25, 0.375 }) |t| {
        try std.testing.expectEqual(@as(f32, 0.5), modDisplayValue(1, 0, t));
    }
}

test "meter span leaves the measured readouts and a gap on each side" {
    const box = Rect{ .x = 28, .y = 190, .w = 904, .h = 72 };
    for ([_]f32{ 66, 94 }) |w| {
        const first, const last = meterSpan(box, 70, w);
        try std.testing.expectEqual(box.x + 70 + style.space_sm, first);
        try std.testing.expectEqual(box.x + box.w, last + style.space_sm + w);
    }
}

test "meter signs do not flicker around zero" {
    var buf: [20]u8 = undefined;
    for ([_]f32{ -0.049, -0.0, 0.049 }) |v| try std.testing.expectEqualStrings("0.0 dB", fmtDb(&buf, v));
    try std.testing.expectEqualStrings("+0.1 dB", fmtDb(&buf, 0.06));
    try std.testing.expectEqualStrings("-0.1 dB", fmtDb(&buf, -0.06));
    try std.testing.expectEqualStrings("0.00", fmtSigned(&buf, -0.004));
    try std.testing.expectEqualStrings("+0.01", fmtSigned(&buf, 0.006));
}

test "upward compression shows measured gain boost in the graphical meter" {
    var unit = ws.FxUnit{ .instance_id = 1, .payload = .{ .comp = ws.dsp.Compressor.init(48_000) } };
    unit.payload.comp.mode = 1;
    unit.payload.comp.attack_ms = 0.1;
    var signal = [_]ws.types.Sample{0.02} ** 1024;
    unit.payload.comp.processBlock(&signal);
    const boost = ws.types.gainToDb(signal[1023] / 0.02);
    try std.testing.expect(boost > 3);
    var rows: [3]MeterRow = undefined;
    var text: [3][20]u8 = undefined;
    const displayed = meterRows(&unit, &rows, &text);
    try std.testing.expectApproxEqAbs(boost / 24, displayed[0].value, 1e-4);
    try std.testing.expectEqualStrings("GAIN UP", displayed[0].label);
}
