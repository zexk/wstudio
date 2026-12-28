const std = @import("std");
const ws = @import("wstudio");
const zgui = @import("zgui");
const format = @import("../ui/format.zig");
const icons = @import("../ui/icons.zig");
const gui_style = @import("style.zig");
const scroll = @import("scroll.zig");
const plot = @import("plot.zig");

pub var hover_status: ?[]const u8 = null;

pub fn noteGridControls(core: anytype, division: []const u8, comptime piano: bool) void {
    gridButton(core, icons.minus ++ "##note-grid-down", "Coarser grid  ", "zG");
    zgui.sameLine(.{ .spacing = 4 });
    zgui.textColored(gui_style.palette.audio, "{s}", .{division});
    zgui.sameLine(.{ .spacing = 4 });
    gridButton(core, icons.plus ++ "##note-grid-up", "Finer grid  ", "zg");
    zgui.sameLine(.{ .spacing = 12 });
    gridButton(core, icons.left ++ "##note-len-down", "Shorter notes  ", if (piano) "[" else "g[");
    zgui.sameLine(.{ .spacing = 4 });
    gridButton(core, icons.right ++ "##note-len-up", "Longer notes  ", if (piano) "]" else "g]");
}

fn gridButton(core: anytype, comptime label: [:0]const u8, comptime hint: []const u8, comptime keys: []const u8) void {
    if (!iconButton(label, hint ++ keys)) return;
    const now_ns = std.Io.Timestamp.now(core.io, .awake).nanoseconds;
    for (keys) |key| core.handleKey(.{ .char = key }, now_ns);
}

pub fn focusRing(draw_list: zgui.DrawList, center: [2]f32, radius: f32, accent: [4]f32) void {
    draw_list.addCircle(.{ .p = center, .r = radius + 3, .col = gui_style.color(accent), .thickness = 1.5 });
}

pub fn focusRect(draw_list: zgui.DrawList, pmin: [2]f32, pmax: [2]f32, rounding: f32, accent: [4]f32) void {
    draw_list.addRect(.{ .pmin = pmin, .pmax = pmax, .col = gui_style.color(accent), .rounding = rounding, .thickness = 2 });
}

pub fn accentMark(draw_list: zgui.DrawList, pmin: [2]f32, pmax: [2]f32, accent: [4]f32) void {
    draw_list.addRectFilled(.{ .pmin = pmin, .pmax = pmax, .col = gui_style.color(accent), .rounding = gui_style.item_rounding });
}

/// A square button carrying a single glyph. The square is the point: ImGui
/// sizes a button to its label's advance width, and these labels come from
/// two fonts with unrelated metrics - the merged Nerd Font icons (see
/// `ui/icons.zig`) and the text face's arrows/math symbols - so left to itself the
/// transport row rendered as four buttons of four different widths, and no
/// two toolbars anywhere lined up. The box is a full frame tall with
/// `space_sm` either side of the glyph.
pub fn iconButton(label: [:0]const u8, tooltip: []const u8) bool {
    return iconButtonFilled(label, tooltip, .{ 0, 0, 0, 0 });
}

/// At rest an icon button is only its glyph; the fill shows on hover, or
/// always when `activeIconButton` marks it live.
fn iconButtonFilled(label: [:0]const u8, tooltip: []const u8, fill: [4]f32) bool {
    const h = zgui.getFrameHeight();
    const w = h + 2 * gui_style.space_sm;
    // Keep ImGui's button and ID. Its actual fill (including a destructive
    // action's hover override) is known only after it has handled input.
    zgui.pushStyleColor4f(.{ .idx = .button, .c = fill });
    zgui.pushStyleColor4f(.{ .idx = .text, .c = .{ 0, 0, 0, 0 } });
    const clicked = zgui.button(label, .{ .w = w, .h = h });
    zgui.popStyleColor(.{ .count = 2 });
    const hovered = zgui.isItemHovered(.{});
    if (hovered) zgui.setMouseCursor(.hand);
    if (zgui.isItemVisible()) {
        const bg = if (hovered) zgui.getStyle().getColor(if (zgui.isItemActive()) .button_active else .button_hovered) else fill;
        const ink = if (bg[3] == 0) gui_style.palette.fg2 else gui_style.legibleOn(bg);
        const glyph = label[0 .. std.mem.indexOf(u8, label, "##") orelse label.len];
        const min = zgui.getItemRectMin();
        const pos = [2]f32{ min[0] + @floor((w - textWidth(glyph)) * 0.5), min[1] + zgui.getStyle().frame_padding[1] };
        zgui.getWindowDrawList().addTextUnformatted(pos, gui_style.color(ink), glyph);
    }
    // A self-evident glyph (play, bypass, close) passes no tooltip: naming
    // it again on hover is noise.
    if (tooltip.len > 0) {
        if (hovered) hover_status = tooltip;
        itemTooltip(tooltip);
    }
    return clicked;
}

pub fn activeIconButton(label: [:0]const u8, tooltip: []const u8, active: bool, accent: [4]f32) bool {
    if (active) return iconButtonFilled(label, tooltip, accent);
    return iconButton(label, tooltip);
}

fn tooltipContents(text: []const u8) void {
    if (std.mem.indexOf(u8, text, "  ")) |split| {
        zgui.textUnformatted(text[0..split]);
        zgui.sameLine(.{ .spacing = 12 });
        zgui.textDisabled("{s}", .{text[split + 2 ..]});
    } else {
        zgui.textUnformatted(text);
    }
}

fn itemTooltip(text: []const u8) void {
    if (!zgui.isItemHovered(.{ .for_tooltip = true })) return;
    _ = zgui.beginTooltip();
    tooltipContents(text);
    zgui.endTooltip();
}

/// A thin rule between a header and what follows. A bare `separator` sits
/// one item spacing under the line above, which reads as stuck to it; the
/// extra gap above lets the rule close the header instead.
pub fn rule() void {
    zgui.dummy(.{ .w = 0, .h = gui_style.space_xs });
    zgui.separator();
}

pub fn viewTitle(comptime fmt: []const u8, args: anytype) void {
    gui_style.pushFont(.display);
    zgui.textDisabled(fmt, args);
    gui_style.popFont();
}

pub fn coloredTitle(col: [4]f32, comptime fmt: []const u8, args: anytype) void {
    gui_style.pushFont(.display);
    zgui.textColored(col, fmt, args);
    gui_style.popFont();
}

/// Continue a `coloredTitle` line in body text, sharing its baseline:
/// `sameLine` aligns tops, which leaves the smaller text riding high.
pub fn besideTitle(spacing: f32) void {
    gui_style.pushFont(.display);
    const title_h = zgui.getTextLineHeight();
    gui_style.popFont();
    zgui.sameLine(.{ .spacing = spacing });
    zgui.setCursorPosY(zgui.getCursorPosY() + @floor((title_h - zgui.getTextLineHeight()) * 0.8));
}

pub fn valueText(comptime fmt: []const u8, args: anytype) void {
    gui_style.pushFont(.heading);
    zgui.text(fmt, args);
    gui_style.popFont();
}

pub fn coloredValue(col: [4]f32, comptime fmt: []const u8, args: anytype) void {
    gui_style.pushFont(.heading);
    zgui.textColored(col, fmt, args);
    gui_style.popFont();
}

/// Compact replacement for persistent shortcut prose. Meaning stays
/// available to mouse users while keyboard users already have status/help.
pub fn hoverHelp(tooltip: []const u8) void {
    zgui.textDisabled(icons.help, .{});
    if (zgui.isItemHovered(.{})) {
        zgui.setMouseCursor(.hand);
        hover_status = tooltip;
    }
    itemTooltip(tooltip);
}

pub fn copyContext(text: []const u8) void {
    if (!zgui.beginPopupContextItem()) return;
    if (zgui.menuItem("Copy", .{})) {
        var buf: [4096]u8 = undefined;
        if (std.fmt.bufPrintZ(&buf, "{s}", .{text})) |value| zgui.setClipboardText(value) else |_| {}
    }
    zgui.endPopup();
}

fn casedLabel(label: []const u8, buf: []u8, comptime convert: anytype) []const u8 {
    if (label.len <= buf.len) return convert(buf, label);
    const ellipsis = "…";
    if (buf.len < ellipsis.len) return "";
    const prefix = format.completeUtf8Prefix(label[0 .. buf.len - ellipsis.len]);
    _ = convert(buf, prefix);
    @memcpy(buf[prefix.len..][0..ellipsis.len], ellipsis);
    return buf[0 .. prefix.len + ellipsis.len];
}

test "GUI caption case keeps long titles and cuts on whole characters" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("A" ** 66 ++ "  BARS 3-9", casedLabel("a" ** 66 ++ "  bars 3-9", &buf, std.ascii.upperString));
    try std.testing.expectEqualStrings("bé…", casedLabel("Béééll", buf[0..7], std.ascii.lowerString));
}

/// A section header used inside a bordered/tinted card column: the label in
/// quiet ink, then a separator and a bit of breathing room before the
/// params. Headers stay uncolored and without icons: an accent bar, glyph
/// and colored title on every panel turned each editor into a row of
/// competing labels. `accent` still colors the section's gate switch.
pub fn sectionTitle(label: []const u8, accent: [4]f32) void {
    _ = sectionTitleGate(label, accent, null);
}

/// The whole section's on/off switch, parked at the right edge of its
/// header strip.
pub const SectionGate = struct {
    id: [:0]const u8,
    on: bool,
    focused: bool = false,
};

/// `sectionTitle` with the section's own on/off switch in the header, the
/// way a hardware panel gates a module from its label strip. As a param row
/// it costs a full line and reads as just another value; up here it reads as
/// what it is - whether the card below does anything. Returns true when the
/// switch was clicked.
pub fn sectionTitleGate(label: []const u8, accent: [4]f32, gate: ?SectionGate) bool {
    const theme = &gui_style.palette;
    const pos = zgui.getCursorScreenPos();
    const start_x = zgui.getCursorPos()[0];
    const avail = zgui.getContentRegionAvail()[0];
    // Capitals here rather than at every call site: titles come from tables
    // the TUI shares, some written in lowercase.
    var caps_buf: [256]u8 = undefined;
    const caps = casedLabel(label, &caps_buf, std.ascii.upperString);
    const text: [:0]const u8 = if (gate != null and gate.?.on) "ON" else "OFF";
    const pill_w = if (gate != null) textWidth(text) + 2 * zgui.getStyle().frame_padding[0] else 0;
    const title_w = if (gate != null) avail - pill_w - gui_style.space_sm else avail;
    // On the line a gate pill or a neighbouring card's tabs sit on.
    zgui.alignTextToFramePadding();
    gui_style.pushFont(.caption);
    var fitted_buf: [256]u8 = undefined;
    const fitted = ellipsizeToWidth(caps, title_w, &fitted_buf, textWidth);
    zgui.textColored(theme.fg2, "{s}", .{fitted});
    gui_style.popFont();
    if (caps.len != label.len or !std.mem.eql(u8, fitted, caps)) fullLabelTooltip(&.{label});

    var clicked = false;
    if (gate) |g| {
        scroll.noteFocusRow(g.focused, pos[1], zgui.getFontSize() + 8);
        zgui.sameLine(.{ .spacing = 0 });
        zgui.setCursorPosX(start_x + @max(0, avail - pill_w));
        var buf: [64]u8 = undefined;
        const btn = std.fmt.bufPrintZ(&buf, "{s}##{s}", .{ text, g.id }) catch text;
        clicked = choiceButton(btn, g.on, accent, .{ .idle_ink = if (g.focused) accent else null });
    }
    return clicked;
}

/// The bordered panel every group of controls sits in: pressed a step into
/// the workspace, with a faint edge. `h` 0 sizes it to its content. Pair with
/// `endCard` whatever this returns, like `beginChild`.
pub fn beginCard(id: [:0]const u8, w: f32, h: f32) bool {
    const theme = &gui_style.palette;
    zgui.pushStyleColor4f(.{ .idx = .child_bg, .c = gui_style.mixColor(theme.bg0, theme.bg1, 0.5) });
    zgui.pushStyleColor4f(.{ .idx = .border, .c = theme.line_soft });
    const open = zgui.beginChild(id, .{
        .w = w,
        .h = h,
        .child_flags = .{ .border = true, .auto_resize_y = h == 0 },
        .window_flags = .{ .no_scrollbar = true, .no_scroll_with_mouse = true },
    });
    // The child has read its colors; popped here so a popup opened inside
    // the card keeps the ordinary border.
    zgui.popStyleColor(.{ .count = 2 });
    return open;
}

pub fn endCard() void {
    zgui.endChild();
}

/// Width of a card holding a row of `cells` knob cells. `Flow` fits a cell
/// only with its trailing gap, and the border takes a pixel each side.
pub fn cardWidth(cells: f32) f32 {
    return cells * (knobCellW() + Flow.gap) + 2 * zgui.getStyle().window_padding[0] + 2;
}

/// How tall a card's content is, read inside it before `endCard`. A row of
/// cards is drawn at the tallest one's height from the last frame, so the
/// row ends on one line.
pub fn cardContentHeight() f32 {
    const style = zgui.getStyle();
    return zgui.getCursorPosY() - style.item_spacing[1] + style.window_padding[1];
}

const toggle_track_w: f32 = 30;

fn toggleWidth(label_w: f32) f32 {
    return toggle_track_w + if (label_w > 0) gui_style.space_sm + label_w else 0;
}

test "GUI toggle covers the label and gap without extending past the text" {
    try std.testing.expectEqual(toggle_track_w, toggleWidth(0));
    try std.testing.expectEqual(@as(f32, 125), toggleWidth(87));
}

/// A pill switch plus its label, laid out as a single row - the drop-in
/// replacement for a labelled `zgui.checkbox`, matching the hand-drawn
/// knob/pad/ADSR look instead of ImGui's default square box. `label`
/// doubles as both the widget id and the displayed text, same convention
/// `zgui.checkbox` itself used at every call site this replaces.
pub fn toggle(label: [:0]const u8, v: *bool) bool {
    const theme = &gui_style.palette;
    const track_w = toggle_track_w;
    const track_h: f32 = 16;
    const row = zgui.getCursorScreenPos();
    const draw_list = zgui.getWindowDrawList();
    // A frame tall, so the pill and its label centre on the buttons and
    // combos a toolbar puts beside them.
    const row_h = zgui.getFrameHeight();
    const origin = [2]f32{ row[0], row[1] + @floor((row_h - track_h) * 0.5) };

    const label_w = textWidth(label);
    const width = toggleWidth(label_w);
    _ = zgui.invisibleButton(label, .{ .w = width, .h = row_h });
    const hovered = zgui.isItemHovered(.{});
    if (hovered) zgui.setMouseCursor(.hand);
    var changed = false;
    if (zgui.isItemActivated()) {
        v.* = !v.*;
        changed = true;
    }
    const on = v.*;

    const track_col = if (on) theme.focus else if (hovered) theme.bg5 else theme.bg4;
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + track_w, origin[1] + track_h }, .col = gui_style.color(track_col), .rounding = track_h * 0.5 });
    const knob_r = track_h * 0.5 - 2;
    const knob_center = [2]f32{
        origin[0] + (if (on) track_w - track_h * 0.5 else track_h * 0.5),
        origin[1] + track_h * 0.5,
    };
    draw_list.addCircleFilled(.{ .p = knob_center, .r = knob_r, .col = gui_style.color(gui_style.legibleOn(track_col)) });

    const label_pos = [2]f32{ row[0] + width - label_w, row[1] + zgui.getStyle().frame_padding[1] };
    draw_list.addTextUnformatted(label_pos, gui_style.color(if (hovered) theme.focus else if (on) theme.fg0 else theme.fg1), label);
    return changed;
}

pub const Choice = struct {
    w: f32 = 0,
    h: f32 = 0,
    /// Label color while not chosen. EQ bands keep their band color here so
    /// a button still matches its node on the graph.
    idle_ink: ?[4]f32 = null,
};

fn choiceUnderline(min: [2]f32, max: [2]f32, accent: [4]f32) void {
    zgui.getWindowDrawList().addRectFilled(.{ .pmin = .{ min[0], max[1] - 2 }, .pmax = max, .col = gui_style.color(accent) });
}

/// One option of a choice: a tab, mode, band, pad or on/off switch. The
/// chosen one sits on the raised surface, inked in `accent` over an accent
/// underline. Filling the chosen option solid with its accent made every
/// editor a row of loud blocks, several per screen.
pub fn choiceButton(label: [:0]const u8, active: bool, accent: [4]f32, args: Choice) bool {
    const theme = &gui_style.palette;
    zgui.pushStyleColor4f(.{ .idx = .button, .c = if (active) theme.bg2 else .{ 0, 0, 0, 0 } });
    zgui.pushStyleColor4f(.{ .idx = .button_hovered, .c = theme.bg3 });
    zgui.pushStyleColor4f(.{ .idx = .button_active, .c = theme.bg1 });
    zgui.pushStyleColor4f(.{ .idx = .text, .c = if (active) accent else args.idle_ink orelse theme.fg2 });
    const clicked = zgui.button(label, .{ .w = args.w, .h = args.h });
    zgui.popStyleColor(.{ .count = 4 });
    if (active) choiceUnderline(zgui.getItemRectMin(), zgui.getItemRectMax(), accent);
    return clicked;
}

/// Keep a complete UTF-8 prefix, allowing room for the ellipsis. Measure
/// in the caller's font, which may differ from the current body font.
pub fn ellipsizeToWidth(text: []const u8, max_width: f32, scratch: []u8, measure: *const fn ([]const u8) f32) []const u8 {
    if (format.completeUtf8Prefix(text).len == text.len and measure(text) <= max_width) return text;
    const ellipsis = "…";
    if (scratch.len < ellipsis.len) return "";
    const room = max_width - measure(ellipsis);
    var lo: usize = 0;
    var hi = @min(text.len, scratch.len - ellipsis.len);
    while (lo < hi) {
        const mid = lo + (hi - lo + 1) / 2;
        if (measure(format.completeUtf8Prefix(text[0..mid])) <= room) lo = mid else hi = mid - 1;
    }
    const prefix = format.completeUtf8Prefix(text[0..lo]);
    @memcpy(scratch[0..prefix.len], prefix);
    @memcpy(scratch[prefix.len..][0..ellipsis.len], ellipsis);
    return scratch[0 .. prefix.len + ellipsis.len];
}

pub fn textWidth(text: []const u8) f32 {
    return zgui.calcTextSize(text, .{})[0];
}

test "GUI ellipsis respects the glyph width and scratch buffer" {
    const fake = struct {
        // Every glyph 10 wide except the ellipsis, so the test can tell
        // "what fits" apart from "how many characters".
        fn measure(text: []const u8) f32 {
            var it = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
            var width: f32 = 0;
            while (it.nextCodepointSlice()) |codepoint| {
                width += if (std.mem.eql(u8, codepoint, "…")) 5 else 10;
            }
            return width;
        }
    }.measure;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("demo.wsj", ellipsizeToWidth("demo.wsj", 80, &buf, fake));
    try std.testing.expectEqualStrings("demo.wsj", ellipsizeToWidth("demo.wsj", 200, &buf, fake));
    // 35px holds three 10px glyphs and the 5px ellipsis exactly.
    try std.testing.expectEqualStrings("dém…", ellipsizeToWidth("démo.wsj", 35, &buf, fake));
    try std.testing.expectEqualStrings("…", ellipsizeToWidth("demo.wsj", 5, &buf, fake));
    try std.testing.expectEqualStrings("d…", ellipsizeToWidth("démo.wsj", 35, buf[0..5], fake));
    try std.testing.expectEqualStrings("d…", ellipsizeToWidth("dé"[0..2], 35, &buf, fake));
    try std.testing.expectEqualStrings("…", ellipsizeToWidth("\u{1D11E}"[0..3], 40, &buf, fake));
    // Narrower than the ellipsis alone: it is still the honest answer, and
    // the caller has already reserved the slot.
    try std.testing.expectEqualStrings("…", ellipsizeToWidth("demo.wsj", 1, &buf, fake));
}

fn fullLabelTooltip(lines: []const []const u8) void {
    if (!zgui.isItemHovered(.{ .for_tooltip = true })) return;
    _ = zgui.beginTooltip();
    zgui.pushTextWrapPos(30 * zgui.getFontSize());
    for (lines) |line| zgui.textUnformatted(line);
    zgui.popTextWrapPos();
    zgui.endTooltip();
}

/// A `choiceButton` with two centred lines, for banks of pads, slices and
/// bands: ImGui centres a two-line label as one block and leaves its lines
/// flush left. `id` is the button's label, so it starts with "##".
pub fn choiceButtonLines(id: [:0]const u8, lines: [2][]const u8, active: bool, accent: [4]f32, args: Choice) bool {
    const clicked = choiceButton(id, active, accent, args);
    const min = zgui.getItemRectMin();
    const max = zgui.getItemRectMax();
    const draw_list = zgui.getWindowDrawList();
    const ink = if (active) accent else args.idle_ink orelse gui_style.palette.fg2;
    const line_h = zgui.getTextLineHeight();
    var y = @floor((min[1] + max[1]) * 0.5) - line_h;
    draw_list.pushClipRect(.{ .pmin = .{ min[0] + gui_style.space_xs, min[1] }, .pmax = .{ max[0] - gui_style.space_xs, max[1] }, .intersect_with_current = true });
    var clipped = false;
    for (lines) |text| {
        var buf: [128]u8 = undefined;
        const fitted = ellipsizeToWidth(text, max[0] - min[0] - 2 * gui_style.space_xs, &buf, textWidth);
        clipped = clipped or !std.mem.eql(u8, text, fitted);
        const x = (min[0] + max[0] - textWidth(fitted)) * 0.5;
        draw_list.addText(.{ x, y }, gui_style.color(ink), "{s}", .{fitted});
        y += line_h;
    }
    draw_list.popClipRect();
    if (clipped) fullLabelTooltip(&lines);
    return clicked;
}

pub const EmptyState = struct {
    id: [:0]const u8,
    title: []const u8,
    explanation: []const u8,
    shortcut: []const u8,
    /// Empty when only a key gets the user out of this state.
    action: [:0]const u8 = "",
    accent: [4]f32,
    width: f32 = 520,
};

/// Shared actionable empty state used by editors with missing source data.
/// The caller owns the action so command routing stays in the view.
pub fn emptyState(args: EmptyState) bool {
    const available = zgui.getContentRegionAvail()[0];
    const width = @min(available, args.width);
    if (available > width) zgui.setCursorPosX(zgui.getCursorPos()[0] + (available - width) * 0.5);
    var clicked = false;
    if (beginCard(args.id, width, 0)) {
        gui_style.pushFont(.heading);
        zgui.textColored(args.accent, "{s}", .{args.title});
        gui_style.popFont();
        zgui.textColored(gui_style.palette.fg2, "{s}", .{args.explanation});
        zgui.dummy(.{ .w = 0, .h = gui_style.space_xs });
        if (args.action.len > 0) {
            clicked = zgui.button(args.action, .{});
            zgui.sameLine(.{ .spacing = gui_style.space_sm });
            zgui.alignTextToFramePadding();
        }
        zgui.textColored(gui_style.palette.fg1, "{s}", .{args.shortcut});
    }
    endCard();
    return clicked;
}

/// Synthesizes a `:load<Enter>` keystroke sequence - the click handler for
/// an `emptyState`'s "LOAD ..." button on sampler/slicer/soundfont's empty
/// states, which all route into the same context-aware `:load` command
/// (see ui/app.zig's `BrowserPurpose`) rather than each view opening the
/// browser directly.
pub fn openLoadCommand(app: anytype) void {
    const now = std.Io.Timestamp.now(app.core.io, .awake).nanoseconds;
    app.core.handleKey(.{ .char = ':' }, now);
    for ("load") |char| app.core.handleKey(.{ .char = char }, now);
    app.core.handleKey(.enter, now);
}

/// A rotary control: drag vertically to change the value, double-click to
/// type an exact one, or scroll while hovered to nudge it a fixed step
/// (**Mod**+scroll = a secondary value when supplied, otherwise a coarser
/// step) - the same convention the TUI's param rows use. Right-click for
/// "Copy value" / "Reset to default" - the latter mirrors the TUI's
/// middle-click reset (`KnobResult.reset`, applied by the caller). Angle
/// sweep and drag mapping follow the usual three-quarter-turn knob
/// convention (135deg through the top to 405deg).
pub const Knob = struct {
    v: *f32,
    /// Secondary value changed by Mod+scroll instead of the dial value.
    modifier_v: ?*f32 = null,
    min: f32,
    max: f32,
    cfmt: [:0]const u8 = "%.3f",
    /// Preformatted readout for params whose display is richer than printf.
    display: ?[]const u8 = null,
    accent: [4]f32,
    focused: bool = false,
    logarithmic: bool = false,
    /// Power curve for ranges containing zero, where a true logarithm is
    /// undefined. Values above 1 reserve more travel for the low end.
    skew: f32 = 1,
    diameter: f32 = knob_diameter,
    /// Hover readout. Off for `knobCell`, which prints its value under the
    /// dial already.
    tooltip: bool = true,
    /// Moved off its default: `knobCell` lifts the name's ink.
    modified: bool = false,
};

pub const KnobResult = struct {
    changed: bool = false,
    modifier_changed: bool = false,
    /// "Reset to default" was picked from the right-click menu. The caller
    /// looks up and applies its own default - see `knob`'s doc comment.
    reset: bool = false,
    /// Mirrors `zgui.isItemActivated()` for the drag surface - callers
    /// building a UI cursor from clicks should check this instead, since
    /// `paramKnob` draws label/value text after the dial and would shift
    /// "last item" queries onto the wrong widget.
    activated: bool = false,
    /// Pointer is on the dial or dragging it. Same reasoning as
    /// `activated`: the caller cannot ask `isItemHovered` after the fact,
    /// because the dial is not the last item by then.
    hot: bool = false,
};

const knob_angle_min: f32 = std.math.pi * 0.75;
const knob_angle_max: f32 = std.math.pi * 2.25;

fn knobValueToT(min: f32, max: f32, value: f32, logarithmic: bool, skew: f32) f32 {
    if (max <= min) return 0;
    if (logarithmic and min > 0 and max > 0) {
        return std.math.clamp(@log(value / min) / @log(max / min), 0, 1);
    }
    const linear = std.math.clamp((value - min) / (max - min), 0, 1);
    return if (skew > 0 and skew != 1) std.math.pow(f32, linear, 1.0 / skew) else linear;
}

fn knobTToValue(min: f32, max: f32, t: f32, logarithmic: bool, skew: f32) f32 {
    if (logarithmic and min > 0 and max > 0) return min * std.math.pow(f32, max / min, t);
    const shaped = if (skew > 0 and skew != 1) std.math.pow(f32, t, skew) else t;
    return min + (max - min) * shaped;
}

/// Where the lit arc starts: zero on a range that crosses it, so a centred
/// pan or an untouched detune shows no arc, and the low end otherwise.
fn knobRestT(min: f32, max: f32, logarithmic: bool, skew: f32) f32 {
    return if (min < 0 and max > 0) knobValueToT(min, max, 0, logarithmic, skew) else 0;
}

/// Splits a printf-style `"%.Nf<suffix>"` format (as used by the slider
/// widgets this replaces) into a precision and trailing unit text.
/// Strips the leading '-' when a negative value rounds to zero at `digits`
/// decimal places, so e.g. -0.3 formatted with "%.0f" reads "0" not "-0".
fn stripNegativeZero(s: []const u8, digits: u2) []const u8 {
    if (s.len < 2 or s[0] != '-' or s[1] != '0') return s;
    var idx: usize = 2;
    if (digits > 0) {
        if (idx >= s.len or s[idx] != '.') return s;
        idx += 1;
        if (idx + digits > s.len) return s;
        for (s[idx .. idx + digits]) |c| {
            if (c != '0') return s;
        }
    }
    return s[1..];
}

/// A value as the GUI shows it: a true minus sign and a thin space before
/// the unit (`-18.0dB` becomes `−18.0 dB`). The shared formatters stay ASCII
/// for the terminal and the clipboard; this is only the on-screen form.
pub fn setNumber(buf: []u8, text: []const u8) []const u8 {
    const units = [_][]const u8{ "dB", "ms", "s", "Hz", "kHz", "%", "st", "ct", "bpm" };
    var w: std.Io.Writer = .fixed(buf);
    for (text, 0..) |c, i| {
        const next_digit = i + 1 < text.len and std.ascii.isDigit(text[i + 1]);
        if (c == '-' and (i == 0 or text[i - 1] == ' ') and next_digit) {
            w.writeAll("\u{2212}") catch return text;
            continue;
        }
        if (i > 0 and std.ascii.isDigit(text[i - 1])) {
            for (units) |unit| {
                if (std.mem.eql(u8, text[i..], unit)) {
                    w.writeAll("\u{2009}") catch return text;
                    break;
                }
            }
        }
        w.writeByte(c) catch return text;
    }
    return w.buffered();
}

fn knobText(buf: []u8, args: Knob) []const u8 {
    var raw_buf: [32]u8 = undefined;
    return setNumber(buf, args.display orelse knobFormatValue(&raw_buf, args.cfmt, args.v.*));
}

fn knobEditFormat(cfmt: [:0]const u8) [:0]const u8 {
    // Display sentinels must never reach InputFloat's printf format.
    if (std.mem.eql(u8, cfmt, format.note_cfmt)) return "%.0f";
    if (std.mem.eql(u8, cfmt, format.pan_cfmt) or std.mem.eql(u8, cfmt, format.filter_cfmt)) return "%.2f";
    return cfmt;
}

fn knobFormatValue(buf: []u8, cfmt: [:0]const u8, value: f32) []const u8 {
    if (std.mem.eql(u8, cfmt, format.pan_cfmt)) return format.panLabel(buf, value);
    if (std.mem.eql(u8, cfmt, format.filter_cfmt)) return format.filterLabel(buf, value);
    if (std.mem.eql(u8, cfmt, format.note_cfmt)) return format.noteLabel(buf, value);
    const at = std.mem.indexOf(u8, cfmt, "%.") orelse {
        const s = std.fmt.bufPrint(buf, "{d:.2}", .{value}) catch return "";
        return stripNegativeZero(s, 2);
    };
    const digit_pos = at + 2;
    if (digit_pos >= cfmt.len) return "";
    const f_pos = std.mem.indexOfScalarPos(u8, cfmt, digit_pos, 'f') orelse return "";
    const suffix = cfmt[f_pos + 1 ..];
    const digits: u2 = switch (cfmt[digit_pos]) {
        '0' => 0,
        '1' => 1,
        '2' => 2,
        else => 3,
    };
    const s = (switch (digits) {
        0 => std.fmt.bufPrint(buf, "{d:.0}{s}", .{ value, suffix }),
        1 => std.fmt.bufPrint(buf, "{d:.1}{s}", .{ value, suffix }),
        2 => std.fmt.bufPrint(buf, "{d:.2}{s}", .{ value, suffix }),
        else => std.fmt.bufPrint(buf, "{d:.3}{s}", .{ value, suffix }),
    }) catch return "";
    return stripNegativeZero(s, digits);
}

/// Draws the dial only (no label/value text). `label` doubles as the
/// widget id, same convention as `zgui.sliderFloat`.
pub fn knob(label: [:0]const u8, args: Knob) KnobResult {
    const theme = &gui_style.palette;
    const radius = args.diameter * 0.5;
    const cursor = zgui.getCursorScreenPos();
    const center = [2]f32{ cursor[0] + radius, cursor[1] + radius };
    const draw_list = zgui.getWindowDrawList();

    _ = zgui.invisibleButton(label, .{ .w = args.diameter, .h = args.diameter });
    scroll.noteFocusRow(args.focused, cursor[1], args.diameter);
    const active = zgui.isItemActive();
    const hovered = zgui.isItemHovered(.{});
    if (hovered or active) zgui.setMouseCursor(.resize_ns);
    const activated = zgui.isItemActivated();
    var changed = false;
    var reset = false;

    if (zgui.beginPopupContextItem()) {
        if (zgui.menuItem("Copy value", .{})) {
            var value_buf: [32]u8 = undefined;
            var clipboard_buf: [32]u8 = undefined;
            const display = args.display orelse knobFormatValue(&value_buf, args.cfmt, args.v.*);
            if (std.fmt.bufPrintZ(&clipboard_buf, "{s}", .{display})) |value| zgui.setClipboardText(value) else |_| {}
        }
        // Same gesture the TUI's param rows offer on a middle-click - see
        // `resetParam`/`resetMouseParam` in the various `ui/editors/*.zig`.
        // The caller applies the actual reset (this widget doesn't know
        // what "default" means for the param it's drawing).
        if (zgui.menuItem("Reset to default", .{})) reset = true;
        zgui.endPopup();
    }

    if (active) {
        const delta = zgui.getMouseDragDelta(.left, .{});
        if (delta[1] != 0) {
            const t0 = knobValueToT(args.min, args.max, args.v.*, args.logarithmic, args.skew);
            const t1 = std.math.clamp(t0 - delta[1] / gui_style.knob_drag_pixels, 0, 1);
            const next = knobTToValue(args.min, args.max, t1, args.logarithmic, args.skew);
            if (next != args.v.*) {
                args.v.* = next;
                changed = true;
            }
            zgui.resetMouseDragDelta(.left);
        }
    }
    var modifier_changed = false;
    if (hovered and gui_style.wheel_delta != 0) {
        gui_style.wheel_consumed = true;
        if (gui_style.modDown() and args.modifier_v != null) {
            const v = args.modifier_v.?;
            const next = std.math.clamp(v.* + gui_style.wheel_delta * 0.05, -1, 1);
            if (next != v.*) {
                v.* = next;
                modifier_changed = true;
            }
        } else {
            const step: f32 = if (gui_style.modDown()) 0.05 else 0.005;
            const t0 = knobValueToT(args.min, args.max, args.v.*, args.logarithmic, args.skew);
            const t1 = std.math.clamp(t0 + gui_style.wheel_delta * step, 0, 1);
            const next = knobTToValue(args.min, args.max, t1, args.logarithmic, args.skew);
            if (next != args.v.*) {
                args.v.* = next;
                changed = true;
            }
        }
    }

    var popup_buf: [80]u8 = undefined;
    const popup_id = std.fmt.bufPrintZ(&popup_buf, "{s}-entry", .{label}) catch label;
    if (hovered and zgui.isMouseDoubleClicked(.left)) zgui.openPopup(popup_id, .{});
    if (zgui.beginPopup(popup_id, .{})) {
        var edit = args.v.*;
        zgui.setNextItemWidth(90);
        zgui.setKeyboardFocusHere(0);
        const edit_cfmt = knobEditFormat(args.cfmt);
        _ = zgui.inputFloat("##value", .{ .v = &edit, .cfmt = edit_cfmt });
        if (zgui.isItemDeactivatedAfterEdit()) {
            const next = std.math.clamp(edit, args.min, args.max);
            if (next != args.v.*) {
                args.v.* = next;
                changed = true;
            }
            zgui.closeCurrentPopup();
        }
        zgui.endPopup();
    }

    const t = knobValueToT(args.min, args.max, args.v.*, args.logarithmic, args.skew);
    const angle = knob_angle_min + (knob_angle_max - knob_angle_min) * t;
    const rest = knob_angle_min + (knob_angle_max - knob_angle_min) * knobRestT(args.min, args.max, args.logarithmic, args.skew);

    draw_list.pathArcTo(.{ .p = center, .r = radius, .amin = knob_angle_min, .amax = knob_angle_max });
    const arc_w: f32 = if (radius >= 16) 4 else 3;
    draw_list.pathStroke(.{ .col = gui_style.color(theme.bg4), .thickness = arc_w });
    if (@abs(angle - rest) > 0.005) {
        draw_list.pathArcTo(.{ .p = center, .r = radius, .amin = @min(rest, angle), .amax = @max(rest, angle) });
        draw_list.pathStroke(.{ .col = gui_style.color(args.accent), .thickness = arc_w });
    }
    draw_list.addCircleFilled(.{ .p = center, .r = radius - arc_w - 3, .col = gui_style.color(if (active or hovered) theme.bg4 else theme.bg3) });
    if (args.focused) focusRing(draw_list, center, radius, args.accent);

    const dir = [2]f32{ @cos(angle), @sin(angle) };
    draw_list.addLine(.{
        .p1 = .{ center[0] + dir[0] * radius * 0.25, center[1] + dir[1] * radius * 0.25 },
        .p2 = .{ center[0] + dir[0] * (radius - arc_w - 4), center[1] + dir[1] * (radius - arc_w - 4) },
        .col = gui_style.color(theme.fg0),
        .thickness = 2,
    });

    if (args.tooltip and (active or zgui.isItemHovered(.{ .for_tooltip = true }))) {
        var value_buf: [48]u8 = undefined;
        _ = zgui.beginTooltip();
        zgui.textUnformatted(knobText(&value_buf, args));
        if (args.modifier_v) |v| zgui.textDisabled("Mod+scroll: curve {d:.2}", .{v.*});
        zgui.endTooltip();
    }

    return .{ .changed = changed, .modifier_changed = modifier_changed, .reset = reset, .activated = activated, .hot = hovered or active };
}

/// A knob plus its label and live value, laid out as a single row - the
/// drop-in replacement for a labelled `zgui.sliderFloat` call.
pub fn paramKnob(label_text: []const u8, id: [:0]const u8, args: Knob) KnobResult {
    const theme = &gui_style.palette;
    const result = knob(id, args);
    zgui.sameLine(.{ .spacing = 8 });
    zgui.beginGroup();
    zgui.textColored(if (args.focused) args.accent else theme.fg1, "{s}", .{label_text});
    var value_buf: [48]u8 = undefined;
    zgui.textDisabled("{s}", .{knobText(&value_buf, args)});
    zgui.endGroup();
    return result;
}

/// A knob as a stacked cell: dial, value, name, each centred in `cell_w`.
/// `paramKnob`'s row form can only ever be one param wide; cells flow left to
/// right and wrap, so a section reads as a block of controls. The value stays
/// on screen, so a panel can be read without hovering each dial. The caller
/// picks `name_ink`, which is how a panel marks the focused param and the
/// ones moved off their default.
pub fn stackedKnob(label_text: []const u8, id: [:0]const u8, args: Knob, cell_w: f32, name_ink: [4]f32) KnobResult {
    const theme = &gui_style.palette;
    zgui.beginGroup();
    // Tight inside the cell only: popped before `endGroup`, so the gap from
    // this cell to the next row stays the normal item spacing.
    pushCellSpacing();
    zgui.setCursorPosX(zgui.getCursorPosX() + @max(0, (cell_w - args.diameter) * 0.5));
    var dial = args;
    dial.tooltip = false;
    const result = knob(id, dial);
    var value_buf: [48]u8 = undefined;
    const value_text = if (result.hot and gui_style.modDown() and args.modifier_v != null)
        std.fmt.bufPrint(&value_buf, "curve {d:.2}", .{args.modifier_v.?.*}) catch ""
    else
        knobText(&value_buf, args);
    cellText(value_text, theme.fg1, cell_w);
    cellName(label_text, name_ink, cell_w);
    // Pins the group's width to the cell grid: without it the group is only
    // as wide as its widest line, and a row of cells would creep left of
    // where the caller's flow math expects the next one.
    zgui.dummy(.{ .w = cell_w, .h = 0 });
    endCell(args.focused);
    return result;
}

/// Wraps a run of `widgets.knobCell`s into rows that fit the card, the way
/// a synth panel packs a module's knobs into a block instead of a list.
/// Controls that need the full card width (an ADSR plot or a
/// named stepper) call `brk` first so they start on their own line.
pub const Flow = struct {
    pub const gap: f32 = 6;

    cell_w: f32,
    avail: f32,
    start_x: f32,
    /// Each cell is centred in a slot this wide. A panel wider than its
    /// cells spreads them across (up to twice a cell's width) instead of
    /// leaving them bunched left of a blank strip.
    slot_w: f32,
    used: f32 = 0,

    pub fn init(cells: usize) Flow {
        const cell_w = knobCellW();
        const avail = zgui.getContentRegionAvail()[0];
        const fit = @max(1, @floor(avail / (cell_w + gap)));
        const per_row = @min(fit, @as(f32, @floatFromInt(@max(cells, 1))));
        return .{
            .cell_w = cell_w,
            .avail = avail,
            .start_x = zgui.getCursorPosX(),
            .slot_w = @min(avail / per_row, 2 * (cell_w + gap)),
        };
    }

    pub fn cell(self: *Flow) void {
        if (self.used > 0 and self.used + self.slot_w <= self.avail + 0.5) {
            zgui.sameLine(.{ .spacing = 0 });
        } else {
            self.used = 0;
        }
        zgui.setCursorPosX(self.start_x + self.used + (self.slot_w - self.cell_w) * 0.5);
        self.used += self.slot_w;
    }

    pub fn brk(self: *Flow) void {
        self.used = 0;
    }
};

/// Width of one `knobCell`, scaled off the current font so a large
/// `gui_font_size` widens the grid instead of overlapping it.
pub const knob_diameter: f32 = 42;

pub fn knobCellW() f32 {
    return @max(68, zgui.getFontSize() * 5.2);
}

pub fn cellText(text: []const u8, col: [4]f32, cell_w: f32) void {
    drawCellText(text, text, col, cell_w);
}

fn drawCellText(text: []const u8, original: []const u8, col: [4]f32, cell_w: f32) void {
    var buf: [128]u8 = undefined;
    const fitted = ellipsizeToWidth(text, cell_w, &buf, textWidth);
    const text_w = textWidth(fitted);
    const x = zgui.getCursorPos()[0];
    zgui.setCursorPosX(x + @max(0, (cell_w - text_w) * 0.5));
    zgui.textColored(col, "{s}", .{fitted});
    if (text.len != original.len or !std.mem.eql(u8, fitted, text)) fullLabelTooltip(&.{original});
}

/// A control's name under its cell, lower-case in every editor: the param
/// tables shared with the terminal write some names capitalised.
pub fn cellName(name: []const u8, ink: [4]f32, cell_w: f32) void {
    var buf: [128]u8 = undefined;
    drawCellText(casedLabel(name, &buf, std.ascii.lowerString), name, ink, cell_w);
}

/// The gap between a cell's dial, value and name: a cell reads as one
/// control, so its lines sit closer than the spacing between controls.
pub const cell_line_gap: f32 = 2;

/// Line spacing inside a cell. Pop with `popStyleVar` before the cell's group
/// ends.
pub fn pushCellSpacing() void {
    zgui.pushStyleVar2f(.{ .idx = .item_spacing, .v = .{ zgui.getStyle().item_spacing[0], cell_line_gap } });
}

// The group includes the caption and any padding above or below a box.
fn endCell(focused: bool) void {
    zgui.popStyleVar(.{});
    zgui.endGroup();
    if (focused) scroll.noteFocusRow(true, zgui.getItemRectMin()[1], zgui.getItemRectSize()[1]);
}

/// `stackedKnob` at the standard cell width. `value_text` is passed in (not
/// derived from `cfmt`) so it is the status bar's string.
pub fn knobCell(label_text: []const u8, id: [:0]const u8, value_text: []const u8, args: Knob) KnobResult {
    const theme = &gui_style.palette;
    var shown = args;
    shown.display = value_text;
    return stackedKnob(label_text, id, shown, knobCellW(), if (args.focused) args.accent else if (args.modified) theme.fg1 else theme.fg2);
}

/// A list-valued param as a grid cell, so enums sit in the same knob grid
/// instead of forcing a full-width `name  -  value  +` row that breaks it
/// (Serum packs its OCT/SEM/FIN/CRS boxes right into the knob block for the
/// same reason). The value box steps on a click - left half down, right
/// half up - or on a scroll while hovered. Returns -1/0/+1 rather than
/// writing a value, since a stepped param's steps belong to the owner (for
/// the synth editor they route through the same `h`/`l` command path a
/// keypress uses, undo included).
pub fn stepperCell(label_text: []const u8, id: [:0]const u8, display: []const u8, accent: [4]f32, focused: bool, width: f32) i8 {
    const theme = &gui_style.palette;
    const cell_w = if (width > 0) width else knobCellW();
    // A captioned stepper shares a row with knob cells: centering the box in
    // the dial's band puts its caption on the same line as theirs.
    const band = if (label_text.len > 0) knob_diameter + cell_line_gap + zgui.getFontSize() else 0;
    zgui.beginGroup();
    pushCellSpacing();
    const delta = stepperBox(id, display, accent, focused, cell_w, band);
    // An empty label is a cell with no caption (a matrix row, where the
    // column position already says which field this is), not a blank line
    // under the box - and with no caption the box itself already pins the
    // group width, so the spacer that does that job is skipped too.
    if (label_text.len > 0) {
        cellName(label_text, if (focused) accent else theme.fg2, cell_w);
        zgui.dummy(.{ .w = cell_w, .h = 0 });
    }
    endCell(focused);
    return delta;
}

/// The stepper's box alone, centred vertically in `band` (no padding when
/// `band` is no taller than the box). Returns -1/0/+1.
pub fn stepperBox(id: [:0]const u8, display: []const u8, accent: [4]f32, focused: bool, cell_w: f32, band: f32) i8 {
    const theme = &gui_style.palette;
    const box_h = zgui.getFontSize() + 8;
    const draw_list = zgui.getWindowDrawList();
    const band_pad: f32 = @max(0, (band - box_h) * 0.5);
    const pad_item = @max(0, band_pad - zgui.getStyle().item_spacing[1]);
    if (band_pad > 0) zgui.dummy(.{ .w = cell_w, .h = pad_item });
    const origin = zgui.getCursorScreenPos();
    _ = zgui.invisibleButton(id, .{ .w = cell_w, .h = box_h });
    if (band == 0) scroll.noteFocusRow(focused, origin[1], box_h);
    const hovered = zgui.isItemHovered(.{});
    if (hovered) zgui.setMouseCursor(.hand);
    var delta: i8 = 0;
    if (zgui.isItemActivated()) {
        delta = if (zgui.getMousePos()[0] < origin[0] + cell_w * 0.5) -1 else 1;
    }
    if (hovered and gui_style.wheel_delta != 0) {
        gui_style.wheel_consumed = true;
        delta = if (gui_style.wheel_delta > 0) 1 else -1;
    }

    // A groove, not a raised button: it holds a value the arrows step.
    const box_col = if (hovered) theme.bg2 else theme.bg0;
    draw_list.addRectFilled(.{
        .pmin = origin,
        .pmax = .{ origin[0] + cell_w, origin[1] + box_h },
        .col = gui_style.color(box_col),
        .rounding = gui_style.item_rounding,
    });
    if (focused) draw_list.addRect(.{
        .pmin = origin,
        .pmax = .{ origin[0] + cell_w, origin[1] + box_h },
        .col = gui_style.color(accent),
        .rounding = gui_style.item_rounding,
        .thickness = 1.5,
    });
    var buf: [128]u8 = undefined;
    const fitted = ellipsizeToWidth(display, cell_w - 16, &buf, textWidth);
    if (!std.mem.eql(u8, fitted, display)) fullLabelTooltip(&.{display});
    const text_w = textWidth(fitted);
    draw_list.addText(
        .{ origin[0] + (cell_w - text_w) * 0.5, origin[1] + 4 },
        gui_style.color(if (focused) accent else theme.fg1),
        "{s}",
        .{fitted},
    );
    if (hovered) {
        const arrow_col = gui_style.color(theme.fg2);
        draw_list.addText(.{ origin[0] + 4, origin[1] + 4 }, arrow_col, "\u{2039}", .{});
        draw_list.addText(.{ origin[0] + cell_w - 11, origin[1] + 4 }, arrow_col, "\u{203A}", .{});
    }
    if (band_pad > 0) zgui.dummy(.{ .w = cell_w, .h = pad_item });
    return delta;
}

/// A param with two to four named options as a joined switch, every option
/// on show: the groove a stepper box sits in, with the chosen option raised
/// and underlined. Longer lists use `stepperBox`, which shows one entry
/// at a time. Centred vertically in `band` like `stepperBox`, so the two
/// line up in a row of cells. Returns the option clicked, if it changed.
pub fn segmentedBox(id: [:0]const u8, names: []const []const u8, chosen: usize, accent: [4]f32, focused: bool, w: f32, band: f32) ?usize {
    const theme = &gui_style.palette;
    const box_h = zgui.getFontSize() + 8;
    const draw_list = zgui.getWindowDrawList();
    const band_pad: f32 = @max(0, (band - box_h) * 0.5);
    const pad_item = @max(0, band_pad - zgui.getStyle().item_spacing[1]);
    if (band_pad > 0) zgui.dummy(.{ .w = w, .h = pad_item });
    const origin = zgui.getCursorScreenPos();
    if (band == 0) scroll.noteFocusRow(focused, origin[1], box_h);
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + w, origin[1] + box_h }, .col = gui_style.color(theme.bg0), .rounding = gui_style.item_rounding });
    // Options share the box's spare room, not its width: an even split cut
    // the longer name of a pair that fits as a whole.
    var names_w: f32 = 0;
    for (names) |name| names_w += zgui.calcTextSize(name, .{})[0];
    const share = (w - names_w) / @as(f32, @floatFromInt(@max(names.len, 1)));
    var x = origin[0];
    var picked: ?usize = null;
    for (names, 0..) |name, i| {
        const seg_w = if (share >= 6) zgui.calcTextSize(name, .{})[0] + share else w / @as(f32, @floatFromInt(names.len));
        defer x += seg_w;
        zgui.setCursorScreenPos(.{ x, origin[1] });
        zgui.pushIntId(@intCast(i));
        const clicked = zgui.invisibleButton(id, .{ .w = seg_w, .h = box_h });
        zgui.popId();
        const hovered = zgui.isItemHovered(.{});
        if (hovered) zgui.setMouseCursor(.hand);
        const active = i == chosen;
        if (active or hovered) {
            const min = [2]f32{ x + 2, origin[1] + 2 };
            const max = [2]f32{ x + seg_w - 2, origin[1] + box_h - 2 };
            draw_list.addRectFilled(.{
                .pmin = min,
                .pmax = max,
                .col = gui_style.color(if (hovered) theme.bg3 else theme.bg2),
                .rounding = gui_style.item_rounding,
            });
            if (active) choiceUnderline(min, max, accent);
        }
        var buf: [128]u8 = undefined;
        const fitted = ellipsizeToWidth(name, seg_w - 6, &buf, textWidth);
        if (!std.mem.eql(u8, fitted, name)) fullLabelTooltip(&.{name});
        const text_w = textWidth(fitted);
        draw_list.addText(.{ x + (seg_w - text_w) * 0.5, origin[1] + 4 }, gui_style.color(if (active) accent else theme.fg2), "{s}", .{fitted});
        if (clicked and !active) picked = i;
    }
    if (focused) draw_list.addRect(.{
        .pmin = origin,
        .pmax = .{ origin[0] + w, origin[1] + box_h },
        .col = gui_style.color(accent),
        .rounding = gui_style.item_rounding,
        .thickness = 1.5,
    });
    zgui.setCursorScreenPos(origin);
    zgui.dummy(.{ .w = w, .h = box_h });
    if (band_pad > 0) zgui.dummy(.{ .w = w, .h = pad_item });
    return picked;
}

/// `segmentedBox` as a grid cell with its caption under it, the switch
/// counterpart of `stepperCell`.
pub fn segmentedCell(label_text: []const u8, id: [:0]const u8, names: []const []const u8, chosen: usize, accent: [4]f32, focused: bool, width: f32) ?usize {
    const theme = &gui_style.palette;
    const cell_w = if (width > 0) width else knobCellW();
    const band = knob_diameter + cell_line_gap + zgui.getFontSize();
    zgui.beginGroup();
    pushCellSpacing();
    const picked = segmentedBox(id, names, chosen, accent, focused, cell_w, band);
    cellName(label_text, if (focused) accent else theme.fg2, cell_w);
    zgui.dummy(.{ .w = cell_w, .h = 0 });
    endCell(focused);
    return picked;
}

/// A param whose values name discrete list entries (a track, a pad, a
/// mode) rather than measuring a continuum - a knob's drag-to-scrub and
/// filled-arc both imply "more/less of a quantity", which misreads for
/// "which one of these". A stepper box showing the resolved name (not the
/// raw number a knob would show) reads as picking an item instead; a click
/// either side of centre or a wheel tick moves one entry. There is no
/// Mod-coarse variant, since "10 items at once" isn't a meaningful step for
/// a short discrete list.
pub const ListStepper = struct {
    v: *f32,
    min: f32,
    max: f32,
    display: []const u8,
    accent: [4]f32,
    focused: bool = false,
};

pub fn listStepper(label_text: []const u8, id: [:0]const u8, args: ListStepper) KnobResult {
    const theme = &gui_style.palette;
    zgui.beginGroup();
    zgui.textColored(if (args.focused) args.accent else theme.fg1, "{s}", .{label_text});
    // stepperBox steps on a click either side of centre and on the wheel.
    const delta = stepperBox(id, args.display, args.accent, args.focused, list_stepper_w, 0);
    zgui.endGroup();
    const next = std.math.clamp(args.v.* + @as(f32, @floatFromInt(delta)), args.min, args.max);
    const changed = next != args.v.*;
    args.v.* = next;
    return .{ .changed = changed, .activated = changed };
}

/// One width for every list box and two-way switch outside a knob grid, so
/// a card of them lines up.
pub const list_stepper_w: f32 = 132;

/// An attack/decay/sustain/release envelope shape you edit by dragging its
/// own nodes, one per parameter. Duration nodes move horizontally; sustain
/// moves vertically. Segment widths use
/// sqrt(duration) so a 5s release doesn't swallow a 5ms attack on screen;
/// this is a visual compromise only, not a to-scale time axis.
pub const Adsr = struct {
    attack: *f32,
    decay: *f32,
    sustain: *f32,
    release: *f32,
    attack_range: [2]f32,
    decay_range: [2]f32,
    release_range: [2]f32,
    curves: [3]*f32,
    accent: [4]f32,
    /// 0=attack, 1=decay, 2=sustain, 3=release - which node (if any) the
    /// external cursor is currently parked on, for the focus ring.
    focused_stage: ?u2 = null,
    height: f32 = 90,
    /// Where a sounding note's envelope is, drawn as a playhead on the curve.
    live: ?EnvLive = null,
};

pub const EnvLive = struct { stage: u2, level: f32 };

pub const AdsrResult = struct {
    /// attack, decay, sustain, release
    changed: [4]bool = .{ false, false, false, false },
    curve_changed: [3]bool = .{ false, false, false },
    activated_stage: ?u2 = null,
};

const adsr_sustain_frac: f32 = 0.16;

fn adsrSegFracs(attack: f32, decay: f32, release: f32) [3]f32 {
    const raw = [3]f32{ @sqrt(@max(attack, 0.001)), @sqrt(@max(decay, 0.001)), @sqrt(@max(release, 0.001)) };
    const sum = raw[0] + raw[1] + raw[2];
    const avail = 1.0 - adsr_sustain_frac;
    return .{ avail * raw[0] / sum, avail * raw[1] / sum, avail * raw[2] / sum };
}

fn nudgeDuration(value: f32, delta: f32, range: [2]f32) f32 {
    // A one-millisecond offset keeps a zero attack or decay movable on the exponential scale.
    const offset: f32 = if (range[0] == 0) 0.001 else 0;
    return std.math.clamp((value + offset) * @exp(delta) - offset, range[0], range[1]);
}

test "GUI envelope duration nudges can leave and return to zero" {
    const range = [2]f32{ 0, 5 };
    const up = nudgeDuration(0, 0.05, range);
    try std.testing.expect(up > 0);
    try std.testing.expectEqual(0, nudgeDuration(up, -0.1, range));
    try std.testing.expectEqual(5, nudgeDuration(4, 1, range));
    try std.testing.expectEqual(0.001, nudgeDuration(0.001, -1, .{ 0.001, 5 }));
}

fn adsrStageIs(stage: ?u2, n: u2) bool {
    return stage != null and stage.? == n;
}

/// Exponent-per-wheel-tick for a duration node's scroll nudge (**Mod** =
/// coarser), matched in spirit to the knob's own Mod-coarse step. Only the
/// duration nodes use this.
fn envelopeScrollStep() f32 {
    return if (gui_style.modDown()) 0.2 else 0.05;
}

fn pointHandle(draw_list: zgui.DrawList, p: [2]f32, hot: bool, focused: bool, accent: [4]f32) void {
    plot.handle(draw_list, p, accent, hot);
    if (focused) focusRing(draw_list, p, plot.handle_r, accent);
}

/// A handle's hit box reaches past the drawn ring: a 10 px target is too
/// small to grab on the first try.
const handle_hit_r: f32 = plot.handle_r + 4;

/// One ADSR node: an invisible square hit box over the curve point, plus the
/// drag and wheel handling behind it. A duration node (`range` non-null)
/// rides the horizontal axis multiplicatively - its range spans decades, so
/// an additive drag would be unusable at the short end. The sustain node
/// (`range` null) is a plain vertical 0..1 level.
fn adsrNode(
    draw_list: zgui.DrawList,
    label: [:0]const u8,
    suffix: []const u8,
    p: [2]f32,
    stage: u2,
    args: Adsr,
    value: *f32,
    range: ?[2]f32,
    result: *AdsrResult,
) void {
    zgui.setCursorScreenPos(.{ p[0] - handle_hit_r, p[1] - handle_hit_r });
    var id_buf: [96]u8 = undefined;
    const nid = std.fmt.bufPrintZ(&id_buf, "{s}-{s}", .{ label, suffix }) catch label;
    _ = zgui.invisibleButton(nid, .{ .w = handle_hit_r * 2, .h = handle_hit_r * 2 });
    const node_active = zgui.isItemActive();
    const node_hovered = zgui.isItemHovered(.{});
    if (node_active or node_hovered) zgui.setMouseCursor(if (range == null) .resize_ns else .resize_ew);
    if (zgui.isItemActivated()) result.activated_stage = stage;
    if (node_active) {
        const delta = zgui.getMouseDragDelta(.left, .{});
        const d = if (range == null) delta[1] else delta[0];
        if (d != 0) {
            value.* = if (range) |r|
                nudgeDuration(value.*, d / gui_style.envelope_drag_pixels, r)
            else
                std.math.clamp(value.* - d / gui_style.envelope_drag_pixels, 0, 1);
            result.changed[stage] = true;
            zgui.resetMouseDragDelta(.left);
        }
    }
    if (node_hovered and gui_style.wheel_delta != 0) {
        gui_style.wheel_consumed = true;
        if (gui_style.modDown() and range != null) {
            const curve_index: usize = if (stage == 3) 2 else stage;
            args.curves[curve_index].* = std.math.clamp(args.curves[curve_index].* + gui_style.wheel_delta * 0.05, -1, 1);
            result.curve_changed[curve_index] = true;
        } else {
            value.* = if (range) |r|
                nudgeDuration(value.*, gui_style.wheel_delta * envelopeScrollStep(), r)
            else
                std.math.clamp(value.* + gui_style.wheel_delta * 0.01, 0, 1);
            result.changed[stage] = true;
        }
    }
    pointHandle(draw_list, p, node_active or node_hovered, adsrStageIs(args.focused_stage, stage), args.accent);
}

pub fn adsrEditor(label: [:0]const u8, args: Adsr) AdsrResult {
    const width = zgui.getContentRegionAvail()[0];
    const height = args.height;
    const origin = zgui.getCursorScreenPos();
    const draw_list = zgui.getWindowDrawList();
    scroll.noteFocusRow(args.focused_stage != null, origin[1], height);
    zgui.dummy(.{ .w = width, .h = height });
    const r = plot.well(draw_list, .{ .x = origin[0], .y = origin[1], .w = width, .h = height });

    const fracs = adsrSegFracs(args.attack.*, args.decay.*, args.release.*);
    const xs = [_]f32{
        0,
        fracs[0],
        fracs[0] + fracs[1],
        fracs[0] + fracs[1] + adsr_sustain_frac,
        fracs[0] + fracs[1] + adsr_sustain_frac + fracs[2],
    };
    const sustain_t = std.math.clamp(args.sustain.*, 0, 1);
    const points = [_][2]f32{
        r.at(xs[0], 0),
        r.at(xs[1], 1),
        r.at(xs[2], sustain_t),
        r.at(xs[3], sustain_t),
        r.at(xs[4], 0),
    };

    // The grid marks the stages, not even quarters: the time axis is
    // sqrt-scaled, so evenly spaced lines would claim a scale it lacks.
    for (xs[1..4]) |x| plot.vline(draw_list, r, x);
    adsrCaptions(draw_list, r, xs, args);

    var trace = plot.Trace.begin(draw_list, args.accent, r.bottom());
    trace.to(points[0]);
    inline for (0..4) |segment| {
        const steps = if (segment == 2) 1 else 24;
        for (1..steps + 1) |step| {
            const t = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(steps));
            const shaped = if (segment == 2) t else ws.dsp.synth_math.bendShape(t, args.curves[if (segment == 3) 2 else segment].*);
            trace.to(.{
                points[segment][0] + (points[segment + 1][0] - points[segment][0]) * t,
                points[segment][1] + (points[segment + 1][1] - points[segment][1]) * shaped,
            });
        }
    }
    trace.end();
    if (args.live) |live| plot.playhead(draw_list, r, adsrLivePoint(points, sustain_t, args, live), args.accent);

    var result = AdsrResult{};

    // Duration nodes drag horizontally and scale exponentially; sustain is a
    // plain vertical 0..1 level - see `adsrNode`.
    adsrNode(draw_list, label, "a", points[1], 0, args, args.attack, args.attack_range, &result);
    adsrNode(draw_list, label, "d", points[2], 1, args, args.decay, args.decay_range, &result);
    adsrNode(draw_list, label, "s", points[3], 2, args, args.sustain, null, &result);
    adsrNode(draw_list, label, "r", points[4], 3, args, args.release, args.release_range, &result);

    // Clear of the focus ring around the dials below.
    zgui.setCursorScreenPos(.{ origin[0], origin[1] + height });
    zgui.dummy(.{ .w = 0, .h = gui_style.space_sm });
    return result;
}

/// Each stage's letter and length in a corner of its band: on the side
/// where the curve is lower, at the top unless the curve rises there too, so
/// the text never sits on the line or a handle. A band too narrow for the
/// text keeps just its letter, or nothing.
fn adsrCaptions(draw_list: zgui.DrawList, r: plot.Rect, xs: [5]f32, args: Adsr) void {
    const letters = [4][]const u8{ "A", "D", "S", "R" };
    const values = [4]?f32{ args.attack.*, args.decay.*, null, args.release.* };
    const sustain = std.math.clamp(args.sustain.*, 0, 1);
    const levels = [5]f32{ 0, 1, sustain, sustain, 0 };
    const inset: f32 = 6;
    for (letters, values, 0..) |letter, value, i| {
        const band = (xs[i + 1] - xs[i]) * r.w;
        var buf: [24]u8 = undefined;
        const full = if (value) |s| durationCaption(&buf, letter, s) else letter;
        const text = if (zgui.calcTextSize(full, .{})[0] + 2 * inset <= band) full else if (band >= 48) letter else continue;
        const right = levels[i + 1] <= levels[i];
        const level = if (right) levels[i + 1] else levels[i];
        const y = if (level < 0.6) r.y else r.bottom() - zgui.getTextLineHeight();
        const x = if (right) r.x + xs[i + 1] * r.w - inset else r.x + xs[i] * r.w + inset;
        plot.caption(draw_list, .{ x, y }, text, right);
    }
}

fn durationCaption(buf: []u8, letter: []const u8, seconds: f32) []const u8 {
    return (if (seconds < 1)
        std.fmt.bufPrint(buf, "{s} {d:.0} ms", .{ letter, seconds * 1000 })
    else
        std.fmt.bufPrint(buf, "{s} {d:.2} s", .{ letter, seconds })) catch letter;
}

/// Where on the drawn curve a voice's envelope sits: the segment of its
/// stage, at the point whose height is its level. Release is placed as if
/// it fell from the sustain level, the only start the plot draws.
fn adsrLivePoint(points: [5][2]f32, sustain: f32, args: Adsr, live: EnvLive) [2]f32 {
    const bend = ws.dsp.synth_math.bendShape;
    const level = std.math.clamp(live.level, 0, 1);
    const seg: usize = live.stage;
    const t: f32 = switch (live.stage) {
        0 => plot.invert(bend, args.curves[0].*, level),
        1 => plot.invert(bend, args.curves[1].*, if (sustain < 1) std.math.clamp((1 - level) / (1 - sustain), 0, 1) else 1),
        2 => 0.5,
        3 => plot.invert(bend, args.curves[2].*, if (sustain > 0) std.math.clamp((sustain - level) / sustain, 0, 1) else 1),
    };
    const shaped = if (live.stage == 2) t else bend(t, args.curves[if (seg == 3) 2 else seg].*);
    const a = points[seg];
    const b = points[seg + 1];
    return .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * shaped };
}

/// A multi-point breakpoint curve, `adsrEditor`'s more elastic cousin: any
/// number of points instead of 3 fixed-role ones, both axes draggable
/// instead of duration-only, and points can be created and removed instead
/// of just repositioned. Scrolling while hovering an existing point nudges
/// just its value (**Mod** = coarser) and leaves its beat position alone -
/// unlike a drag, a wheel tick is unambiguous here since only one of the
/// two axes is a natural "nudge a little" quantity. Used by the automation
/// view today; the point/range args carry nothing automation-specific, so
/// an LFO shape editor can reuse it later.
///
/// Allocation-free like every other widget here: point count changes
/// (insert/remove) go through the caller's own storage (e.g.
/// `dsp/automation.zig`'s `setPoint`/`removePoint`), this just reports what
/// the user asked for. A dragged point's beat is clamped between its
/// immediate neighbors (never crosses them) specifically so its index into
/// `args.points` stays stable for the whole drag - `moved` addresses the
/// point by that index, not by beat, so the caller can mutate it in place
/// with no search.
pub const CurvePoint = ws.dsp.automation.AutomationPoint;

pub const Curve = struct {
    points: []const CurvePoint,
    /// Visible beat span, `[0, beat_hi]` - clips are always clip-relative
    /// from beat 0, so there's no separate lower bound to carry.
    beat_hi: f64,
    value_lo: f32,
    value_hi: f32,
    /// Grid line spacing and drag/insert snap increment, in beats. 0
    /// disables both the grid and snapping.
    snap_beats: f64 = 0.25,
    /// Display-only subdivisions. Independent from snapping so editors can
    /// preview a useful grid before quantized editing exists.
    grid_divisions: u8 = 0,
    fill: bool = false,
    transparent: bool = false,
    default_value: ?f32 = null,
    unbounded_values: bool = false,
    accent: [4]f32,
    /// Which point (if any) the external cursor is currently parked on,
    /// for the focus ring - mirrors `Adsr.focused_stage`.
    focused_index: ?usize = null,
    /// Unit name for the hover tooltip's x-axis reading (e.g. "0.40
    /// beats"). Override for a non-timeline x-axis - the LFO shape editor
    /// passes "phase" since its x-axis is a 0..1 cycle fraction, not a
    /// musical beat position.
    x_unit_label: []const u8 = "beats",
    /// Continuous per-point segment bends (parallel to `points`), for
    /// callers whose curve isn't automation's three-way `Curve` enum - the
    /// LFO shape editor passes `LfoShapePoint.curve`. When set, it replaces
    /// each point's enum shape for drawing.
    bends: ?[]const f32 = null,
    /// Defaults to the rest of the content region, like every other widget
    /// here - override to inset the plot within a caller's own chrome
    /// (axis labels, ruler, ...) instead of owning the full width.
    width: ?f32 = null,
    height: f32 = 220,
    /// Values at even steps across the span, drawn as the curve in place of
    /// the segments between `points`. For a line that depends on more than
    /// the points being edited.
    trace: ?[]const f32 = null,
    /// A playhead at this (beat, value), for a curve the engine is reading
    /// right now.
    live: ?[2]f32 = null,
};

pub const CurveResult = struct {
    /// An existing point was dragged - apply as `points[index] = .{beat,
    /// value}` (safe in place: see the neighbor-clamp note above).
    moved: ?struct { index: usize, beat: f64, value: f32 } = null,
    /// A click on empty plot area - insert a new point here.
    inserted: ?struct { beat: f64, value: f32 } = null,
    /// A double-click on an existing point - remove whatever sits at this
    /// exact beat.
    removed: ?f64 = null,
    activated_index: ?usize = null,
};

fn curveToScreen(origin: [2]f32, w: f32, h: f32, beat_hi: f64, vlo: f32, vhi: f32, beat: f64, value: f32) [2]f32 {
    const tx: f32 = if (beat_hi > 0) @floatCast(std.math.clamp(beat / beat_hi, 0, 1)) else 0;
    const vspan = vhi - vlo;
    const ty: f32 = if (vspan != 0) std.math.clamp((value - vlo) / vspan, 0, 1) else 0;
    return .{ origin[0] + tx * w, origin[1] + (1.0 - ty) * h };
}

fn snappedCurveBeat(raw: f64, fallback: f64, lo: f64, hi: f64, snap: f64) f64 {
    if (lo > hi) return fallback;
    var beat = std.math.clamp(raw, lo, hi);
    if (snap > 0) beat = @round(beat / snap) * snap;
    return std.math.clamp(beat, lo, hi);
}

fn curveValueAtY(y: f32, origin_y: f32, height: f32, lo: f32, hi: f32, unbounded: bool) f32 {
    const raw = (y - origin_y) / height;
    const norm = 1.0 - if (unbounded) raw else std.math.clamp(raw, 0, 1);
    return lo + norm * (hi - lo);
}

fn curveGridStep(beat_hi: f64, snap: f64, width: f32) f64 {
    const max_lines = @max(1, @as(u32, @intFromFloat(@floor(@max(width, 1) / 4))));
    return snap * @max(1, @ceil(beat_hi / snap / @as(f64, @floatFromInt(max_lines))));
}

/// One segment between two points, shaped by the point it leaves: an
/// automation curve kind, or a continuous bend (see `Curve.bends`). A plain
/// straight line here would draw a hold or an ease as a ramp - a picture of
/// a curve the engine is not playing.
const SegmentShape = union(enum) { kind: ws.dsp.automation.Curve, bend: f32 };

fn traceSegment(trace: *plot.Trace, a: [2]f32, b: [2]f32, shape: SegmentShape) void {
    switch (shape) {
        .kind => |kind| switch (kind) {
            .linear => trace.to(b),
            .hold => {
                trace.to(.{ b[0], a[1] });
                trace.to(b);
            },
            // The value axis follows smoothstep, matching
            // `automation.interpolate`, while x stays even.
            .ease => for (1..25) |i| {
                const t = @as(f32, @floatFromInt(i)) / 24;
                trace.to(.{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t * t * (3.0 - 2.0 * t) });
            },
        },
        .bend => |bend| for (1..25) |i| {
            const t = @as(f32, @floatFromInt(i)) / 24;
            const shaped = if (bend == 0) t else ws.dsp.synth.bendShape(t, bend);
            trace.to(.{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * shaped });
        },
    }
}

pub fn curveEditor(label: [:0]const u8, args: Curve) CurveResult {
    const width = args.width orelse zgui.getContentRegionAvail()[0];
    const height = args.height;
    const origin = zgui.getCursorScreenPos();
    const draw_list = zgui.getWindowDrawList();
    var result = CurveResult{};
    scroll.noteFocusRow(args.focused_index != null, origin[1], height);

    // A transparent curve overlays a caller's own canvas (the piano roll's
    // rows), so its values map onto the full rect; a standalone one sits in
    // a well and maps onto the well's padded inside.
    const outer = plot.Rect{ .x = origin[0], .y = origin[1], .w = width, .h = height };
    const area = if (args.transparent) outer else plot.well(draw_list, outer);
    const o = [2]f32{ area.x, area.y };
    if (args.grid_divisions > 1) plot.grid(draw_list, area, args.grid_divisions, args.grid_divisions);
    if (args.snap_beats > 0 and args.beat_hi > 0) {
        const grid_step = curveGridStep(args.beat_hi, args.snap_beats, area.w);
        var b: f64 = grid_step;
        while (b < args.beat_hi) : (b += grid_step) plot.vline(draw_list, area, @floatCast(b / args.beat_hi));
    }
    // A range that crosses zero fills toward zero, so a bipolar shape reads
    // as swinging around its centre rather than rising from the floor.
    const bipolar = args.value_lo < 0 and args.value_hi > 0;
    const zero_t = if (bipolar) -args.value_lo / (args.value_hi - args.value_lo) else 0;
    if (bipolar and !args.transparent) plot.axis(draw_list, area, zero_t);
    const base_y: ?f32 = if (args.fill) area.at(0, zero_t)[1] else null;

    // Background hit-region first so the per-node buttons below (submitted
    // later) can still be interacted with despite overlapping it - a click
    // that lands outside every node's small circle falls through to this
    // and inserts a new point there. allowOverlap is required: imgui's
    // default is the opposite (an earlier, larger item blocks hover to
    // anything under it), so without this the nodes would never see clicks.
    zgui.setCursorScreenPos(origin);
    zgui.setNextItemAllowOverlap();
    _ = zgui.invisibleButton(label, .{ .w = width, .h = height });
    const bg_activated = zgui.isItemActivated();
    const bg_mouse = zgui.getMousePos();

    const screen = struct {
        fn f(a: plot.Rect, c: Curve, beat: f64, value: f32) [2]f32 {
            return curveToScreen(.{ a.x, a.y }, a.w, a.h, c.beat_hi, c.value_lo, c.value_hi, beat, value);
        }
    }.f;
    if (args.trace) |values| {
        var trace = plot.Trace.begin(draw_list, args.accent, base_y);
        for (values, 0..) |value, i| {
            const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(@max(1, values.len - 1)));
            trace.to(screen(area, args, t * args.beat_hi, value));
        }
        trace.end();
    } else if (args.points.len > 0) {
        var trace = plot.Trace.begin(draw_list, args.accent, base_y);
        const first = screen(area, args, 0, args.points[0].value);
        trace.to(.{ area.x, first[1] });
        trace.to(first);
        var prev = first;
        // The lead-in above is flat, so the shape of the run into the first
        // point never matters; from there on a segment is shaped by the
        // point it leaves.
        var prev_shape: SegmentShape = .{ .kind = .linear };
        for (args.points, 0..) |p, i| {
            const cur = screen(area, args, p.beat, p.value);
            traceSegment(&trace, prev, cur, prev_shape);
            prev_shape = if (args.bends) |bends| .{ .bend = if (i < bends.len) bends[i] else 0 } else .{ .kind = p.curve };
            prev = cur;
        }
        trace.to(.{ area.x + area.w, prev[1] });
        trace.end();
    } else if (args.default_value) |value| {
        const y = screen(area, args, 0, value)[1];
        var trace = plot.Trace.begin(draw_list, args.accent, base_y);
        trace.to(.{ area.x, y });
        trace.to(.{ area.x + area.w, y });
        trace.end();
    }
    if (args.live) |live| plot.playhead(draw_list, area, screen(area, args, live[0], live[1]), args.accent);

    for (args.points, 0..) |p, i| {
        const center = screen(area, args, p.beat, p.value);
        zgui.setCursorScreenPos(.{ center[0] - handle_hit_r, center[1] - handle_hit_r });
        var id_buf: [96]u8 = undefined;
        const nid = std.fmt.bufPrintZ(&id_buf, "{s}-{d}", .{ label, i }) catch label;
        _ = zgui.invisibleButton(nid, .{ .w = handle_hit_r * 2, .h = handle_hit_r * 2 });
        const node_active = zgui.isItemActive();
        const node_hovered = zgui.isItemHovered(.{});
        if (node_active or node_hovered) zgui.setMouseCursor(.resize_all);
        if (zgui.beginPopupContextItem()) {
            if (zgui.menuItem("Delete point", .{})) result.removed = p.beat;
            zgui.endPopup();
        }
        if (zgui.isItemActivated()) result.activated_index = i;
        if (node_hovered and zgui.isMouseDoubleClicked(.left)) result.removed = p.beat;
        if (node_active and result.removed == null) {
            const mouse = zgui.getMousePos();
            const lo_beat: f64 = if (i == 0) 0 else args.points[i - 1].beat + args.snap_beats;
            const hi_beat: f64 = if (i + 1 == args.points.len) args.beat_hi else args.points[i + 1].beat - args.snap_beats;
            const raw_beat: f64 = if (args.beat_hi > 0) @as(f64, (mouse[0] - o[0]) / area.w) * args.beat_hi else p.beat;
            const new_beat = snappedCurveBeat(raw_beat, p.beat, lo_beat, hi_beat, args.snap_beats);
            const new_value = curveValueAtY(mouse[1], o[1], area.h, args.value_lo, args.value_hi, args.unbounded_values);
            if (new_beat != p.beat or new_value != p.value) result.moved = .{ .index = i, .beat = new_beat, .value = new_value };
        }
        if (node_hovered and result.moved == null and gui_style.wheel_delta != 0) {
            gui_style.wheel_consumed = true;
            const step_frac: f32 = if (gui_style.modDown()) 0.05 else 0.005;
            const step: f32 = step_frac * (args.value_hi - args.value_lo);
            const wanted = p.value + gui_style.wheel_delta * step;
            const new_value = if (args.unbounded_values) wanted else std.math.clamp(wanted, args.value_lo, args.value_hi);
            if (new_value != p.value) result.moved = .{ .index = i, .beat = p.beat, .value = new_value };
        }
        if (node_active or zgui.isItemHovered(.{ .for_tooltip = true })) {
            var buf: [32]u8 = undefined;
            _ = zgui.beginTooltip();
            zgui.text("{d:.2} {s}  /  {s}", .{ p.beat, args.x_unit_label, knobFormatValue(&buf, "%.2f", p.value) });
            zgui.endTooltip();
        }
        pointHandle(draw_list, center, node_active or node_hovered, args.focused_index != null and args.focused_index.? == i, args.accent);
    }

    if (bg_activated and result.moved == null and result.removed == null and result.activated_index == null) {
        const raw_beat: f64 = if (args.beat_hi > 0) @as(f64, (bg_mouse[0] - o[0]) / area.w) * args.beat_hi else 0;
        const beat = snappedCurveBeat(raw_beat, 0, 0, args.beat_hi, args.snap_beats);
        const norm = 1.0 - std.math.clamp((bg_mouse[1] - o[1]) / area.h, 0, 1);
        const value = args.value_lo + norm * (args.value_hi - args.value_lo);
        result.inserted = .{ .beat = beat, .value = value };
    }

    zgui.setCursorScreenPos(.{ origin[0], origin[1] + height });
    return result;
}

test "GUI knob entry uses numeric formats for custom display labels" {
    try std.testing.expectEqualStrings("%.0f", knobEditFormat(format.note_cfmt));
    try std.testing.expectEqualStrings("%.2f", knobEditFormat(format.pan_cfmt));
    try std.testing.expectEqualStrings("%.2f", knobEditFormat(format.filter_cfmt));
    try std.testing.expectEqualStrings("%.1f dB", knobEditFormat("%.1f dB"));
}

test "setNumber typesets the minus and the unit gap only" {
    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("\u{2212}18.0\u{2009}dB", setNumber(&buf, "-18.0dB"));
    try std.testing.expectEqualStrings("100\u{2009}%", setNumber(&buf, "100%"));
    try std.testing.expectEqualStrings("4.0:1", setNumber(&buf, "4.0:1"));
    try std.testing.expectEqualStrings("-inf", setNumber(&buf, "-inf"));
    try std.testing.expectEqualStrings("off", setNumber(&buf, "off"));
    try std.testing.expectEqualStrings("2x", setNumber(&buf, "2x"));
}

test "curve beat snapping preserves ordering and bounds" {
    try std.testing.expectEqual(@as(f64, 0.5), snappedCurveBeat(0.9, 0.5, 0.65, 0.25, 0.25));
    try std.testing.expectEqual(@as(f64, 1.2), snappedCurveBeat(1.2, 0.0, 0.0, 1.2, 0.7));
    try std.testing.expectEqual(@as(f64, 0.3), snappedCurveBeat(0.26, 0.0, 0.3, 0.8, 0.25));
}

test "curve value drag can continue beyond visible bounds" {
    try std.testing.expectEqual(@as(f32, 20), curveValueAtY(-100, 0, 100, 0, 10, true));
    try std.testing.expectEqual(@as(f32, 10), curveValueAtY(-100, 0, 100, 0, 10, false));
}

test "curve grid bounds work while preserving snap intervals" {
    try std.testing.expectEqual(@as(f64, 0.25), curveGridStep(16, 0.25, 800));
    try std.testing.expectEqual(@as(f64, 4000), curveGridStep(1_000_000, 0.25, 1000));
}

test "a bipolar knob lights from zero" {
    const testing = std.testing;
    try testing.expectApproxEqAbs(@as(f32, 0.5), knobRestT(-1, 1, false, 1), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 60.0 / 72.0), knobRestT(-60, 12, false, 1), 1e-6);
    try testing.expectEqual(@as(f32, 0), knobRestT(0, 1, false, 1));
    try testing.expectEqual(@as(f32, 0), knobRestT(-60, 0, false, 1));
    try testing.expectEqual(@as(f32, 0), knobRestT(20, 20_000, true, 1));
}

test "GUI sampler time ranges rest at the minimum for a fixed release" {
    try std.testing.expectEqual(0, knobValueToT(0.0005, 0.0005, 0.0005, true, 1));
}

test "knob mappings preserve values while expanding useful low ranges" {
    const testing = std.testing;
    const log_mid = knobTToValue(0.001, 10, 0.5, true, 1);
    try testing.expectApproxEqAbs(@as(f32, 0.1), log_mid, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), knobValueToT(0.001, 10, log_mid, true, 1), 1e-6);

    const skew_mid = knobTToValue(0, 10, 0.5, false, 3);
    try testing.expectApproxEqAbs(@as(f32, 1.25), skew_mid, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), knobValueToT(0, 10, skew_mid, false, 3), 1e-6);
    try testing.expectEqual(@as(f32, 0), knobTToValue(0, 10, 0, false, 3));
}
