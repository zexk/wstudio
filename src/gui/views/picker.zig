const std = @import("std");
const ws = @import("wstudio");
const zgui = @import("zgui");
const icons = @import("../../ui/icons.zig");
const widgets = @import("../widgets.zig");
const spectrum_ed = @import("../../ui/editors/fx_editor.zig");
const preset_ed = @import("../../ui/editors/preset_picker.zig");
const fuzzy = @import("../../ui/fuzzy.zig");
const style = @import("../style.zig");
const app_mod = @import("../../ui/app.zig");
const scroll = @import("../scroll.zig");

const color = style.color;
const theme = &style.palette;

/// Paint a Telescope-style modal in its own top-level ImGui window so its
/// backdrop, panel, and entries always render above the workspace. A real
/// borderless child sized to the panel's inner area makes
/// `drawInstrument`/`drawFx`/`drawPreset`'s entries actual children of the
/// panel - clipped and scrollable to it - instead of raw draw-list content
/// that happily overruns the panel's edges. Pair with `endOverlay`.
pub fn beginOverlay() void {
    const window_pos = zgui.getWindowPos();
    const window_size = zgui.getWindowSize();
    zgui.setNextWindowPos(.{ .x = window_pos[0], .y = window_pos[1], .cond = .always });
    zgui.setNextWindowSize(.{ .w = window_size[0], .h = window_size[1], .cond = .always });
    zgui.pushStyleColor4f(.{ .idx = .window_bg, .c = .{ 0, 0, 0, 0.68 } });
    _ = zgui.begin("Picker Overlay", .{ .flags = .{
        .no_title_bar = true,
        .no_move = true,
        .no_resize = true,
        .no_collapse = true,
        .no_docking = true,
        .no_saved_settings = true,
        .no_scrollbar = true,
        .no_scroll_with_mouse = true,
    } });
    zgui.popStyleColor(.{});
    const draw_list = zgui.getWindowDrawList();

    const panel_w = @min(window_size[0] - 80, 920);
    const panel_h = @min(window_size[1] - 64, 620);
    const panel = .{
        window_pos[0] + (window_size[0] - panel_w) * 0.5,
        window_pos[1] + (window_size[1] - panel_h) * 0.42,
    };
    draw_list.addRectFilled(.{
        .pmin = panel,
        .pmax = .{ panel[0] + panel_w, panel[1] + panel_h },
        .col = color(theme.bg1),
        .rounding = style.panel_rounding,
    });
    draw_list.addRect(.{
        .pmin = panel,
        .pmax = .{ panel[0] + panel_w, panel[1] + panel_h },
        .col = color(theme.line),
        .rounding = style.panel_rounding,
        .thickness = 1,
    });
    zgui.setCursorScreenPos(.{ panel[0] + 18, panel[1] + 16 });
    zgui.pushStyleColor4f(.{ .idx = .child_bg, .c = .{ 0, 0, 0, 0 } });
    _ = zgui.beginChild("telescope-panel-content", .{
        .w = panel_w - 36,
        .h = panel_h - 32,
        .window_flags = .{ .no_scrollbar = true },
    });
}

pub fn endOverlay() void {
    // The panel child is shared. Start at its heading on reopening, then
    // follow the cursor if the initial selection is farther down the list.
    if (zgui.isWindowAppearing()) {
        scroll.clearFocusRow();
        zgui.setScrollY(0);
    } else scroll.scrollFocusIntoView();
    zgui.endChild();
    zgui.popStyleColor(.{});
    zgui.end();
}

/// Row width inside the overlay panel. `pub` so the file browser - a picker
/// in everything but name - lays its entries out on the same measure.
pub fn overlayWidth() f32 {
    return @min(zgui.getContentRegionAvail()[0], 884);
}

/// The title over a run of rows, in the caption capitals every card header
/// uses. `detail` says what kind of rows they are, in quiet ink.
pub fn groupHeader(name: []const u8, detail: []const u8) void {
    zgui.alignTextToFramePadding();
    var buf: [64]u8 = undefined;
    const len = @min(name.len, buf.len);
    style.pushFont(.caption);
    zgui.textColored(theme.fg2, "{s}", .{std.ascii.upperString(buf[0..len], name[0..len])});
    if (detail.len > 0) {
        zgui.sameLine(.{});
        zgui.textColored(theme.fg3, "{s}", .{detail});
    }
    style.popFont();
}

/// A picker row's surface, and the accent bar that marks the cursor's row.
/// Only that row carries a bar: one on every row plus a frame on the chosen
/// one gave the list competing edges.
///
/// The bar is the row's own rect clipped to its left edge, not a 4px rect of
/// its own: ImGui clamps a corner radius to half the smaller side, so a
/// narrow rect rounds tighter than the row behind it and its square corners
/// poke past the row's rounded ones.
pub fn rowSurface(draw_list: zgui.DrawList, origin: [2]f32, size: [2]f32, selected: bool, hovered: bool, accent: [4]f32) void {
    const pmax = [2]f32{ origin[0] + size[0], origin[1] + size[1] };
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = pmax, .col = color(if (selected or hovered) theme.bg3 else theme.bg2), .rounding = style.item_rounding });
    if (!selected) return;
    draw_list.pushClipRect(.{ .pmin = origin, .pmax = .{ origin[0] + accent_bar_w, pmax[1] }, .intersect_with_current = true });
    draw_list.addRectFilled(.{ .pmin = origin, .pmax = pmax, .col = color(accent), .rounding = style.item_rounding });
    draw_list.popClipRect();
}

/// Every picker overlay opens the same way the TUI's does: what it does,
/// what it acts on, how many rows survived the filter, the filter itself,
/// and a one-line subtitle. `pub` so the file browser heads up the same way.
pub fn header(accent: [4]f32, title: []const u8, target: []const u8, subtitle: []const u8, count: usize, filter: []const u8) void {
    widgets.coloredTitle(accent, "{s}", .{title});
    zgui.pushTextWrapPos(0);
    defer zgui.popTextWrapPos();
    if (target.len > 0) {
        const target_w = zgui.calcTextSize(target, .{})[0] + zgui.calcTextSize("\"\"", .{})[0];
        if (headerFits(lineRoom(), style.space_sm, target_w, null)) widgets.besideTitle(style.space_sm);
        zgui.textColored(theme.audio, "\"{s}\"", .{target});
    }
    if (filter.len > 0) searchLabel(filter, count, target.len == 0);
    if (subtitle.len > 0) zgui.textColored(theme.fg2, "{s}", .{subtitle});
    widgets.rule();
}

fn lineRoom() f32 {
    const right = zgui.getCursorScreenPos()[0] + zgui.getContentRegionAvail()[0];
    return right - zgui.getItemRectMax()[0];
}

/// SameLine goes back to the top of the taller title. Carry the preceding
/// body text's baseline through the search term and match count.
fn besideText(spacing: f32) void {
    const y = zgui.getItemRectMin()[1];
    zgui.sameLine(.{ .spacing = spacing });
    zgui.setCursorScreenPos(.{ zgui.getCursorScreenPos()[0], y });
}

fn headerFits(room: f32, gap: f32, text_w: f32, count_w: ?f32) bool {
    const extra = if (count_w) |w| style.space_sm + w else 0;
    return gap + text_w + extra <= room;
}

test "picker headers reserve the match count and both gaps before staying on one line" {
    const need = style.space_md + 110 + style.space_sm + 72;
    try std.testing.expect(headerFits(need, style.space_md, 110, 72));
    try std.testing.expect(!headerFits(need - 1, style.space_md, 110, 72));
    try std.testing.expect(headerFits(need - 1, style.space_md, 110, null));
    try std.testing.expect(!headerFits(600, style.space_sm, 640, null));
}

/// Keep the filter and count together if they fit on a fresh line. Browser
/// search only moves the cursor, so it has no match count.
pub fn searchLabel(filter: []const u8, count: ?usize, beside_title: bool) void {
    const prefix: []const u8 = if (count != null) "/" else "search: ";
    var buf: [32]u8 = undefined;
    const matches = if (count) |n| std.fmt.bufPrint(&buf, "{d} match{s}", .{ n, if (n == 1) "" else "es" }) catch unreachable else "";
    const count_w = if (count != null) zgui.calcTextSize(matches, .{})[0] else null;
    const text_w = zgui.calcTextSize(prefix, .{})[0] + zgui.calcTextSize(filter, .{})[0];
    if (headerFits(lineRoom(), style.space_md, text_w, count_w)) {
        if (beside_title) widgets.besideTitle(style.space_md) else besideText(style.space_md);
    }
    zgui.textColored(theme.focus, "{s}{s}", .{ prefix, filter });
    if (count_w) |w| {
        if (headerFits(lineRoom(), style.space_sm, w, null)) besideText(style.space_sm);
        zgui.textColored(theme.fg2, "{s}", .{matches});
    }
}

/// The "nothing here" line the picker overlays share, worded like the TUI's
/// (tui/views/picker.zig): a filter that hid everything explains itself,
/// otherwise the list says what it is missing. `pub` so the param picker and
/// the file browser fall back the same way.
pub fn emptyRow(hidden_by_filter: bool, filter: []const u8, empty_label: []const u8) void {
    zgui.pushTextWrapPos(0);
    defer zgui.popTextWrapPos();
    if (hidden_by_filter) {
        zgui.textColored(theme.fg2, "no match for /{s}", .{filter});
    } else {
        zgui.textColored(theme.fg2, "{s}", .{empty_label});
    }
}

pub fn selectInstrument(app: anytype, ordinal: usize, now_ns: i96) void {
    app.core.clickInstrumentPickerItem(ordinal, now_ns);
}

pub fn dismiss(app: anytype, now_ns: i96) void {
    app.core.handleKey(.escape, now_ns);
}

/// Submitting a filter selects the first match. Preview that same result
/// while typing, leaving the old cursor intact for Escape.
fn displayCursor(cursor: usize, count: usize, searching: bool) usize {
    return if (searching) 0 else @min(cursor, count -| 1);
}

test "picker preview selects the first match and cancellation restores the original cursor" {
    try std.testing.expectEqual(0, displayCursor(18, 3, true));
    try std.testing.expectEqual(0, displayCursor(2, 8, true));
    try std.testing.expectEqual(18, displayCursor(18, 24, false));
    try std.testing.expectEqual(2, displayCursor(18, 3, false));
    try std.testing.expectEqual(0, displayCursor(18, 0, false));
}

/// Reaching the first result from below also brings the heading into view.
/// Leave the usual scroll margin alone while the row is still on screen.
fn focusTop(ordinal: usize, row_y: f32, panel_y: f32, offset: f32) f32 {
    return if (ordinal == 0 and row_y < panel_y) panel_y - offset else row_y;
}

pub fn noteFocusRow(ordinal: usize, row_y: f32, height: f32) void {
    const top = focusTop(ordinal, row_y, zgui.getWindowPos()[1], zgui.getScrollY());
    scroll.noteFocusRow(true, top, row_y + height - top);
}

test "picker jumps include the heading only above the first off-screen result" {
    try std.testing.expectEqual(@as(f32, -480), focusTop(0, -360, 120, 600));
    try std.testing.expectEqual(@as(f32, -360), focusTop(1, -360, 120, 600));
    try std.testing.expectEqual(@as(f32, 180), focusTop(0, 180, 120, 60));
    try std.testing.expectEqual(@as(f32, 38), focusTop(0, 118, 119, 81));
}

pub fn drawInstrument(app: anytype) void {
    var item_buf: [app_mod.instrument_picker_items.len]app_mod.InstrumentPickerItem = undefined;
    const items = app.core.filteredInstrumentPickerItems(&item_buf);
    const filter = app.core.activeInstrumentFilter();
    const external_count = app.core.filteredInstrumentPluginCount();
    const total_count = items.len + external_count;
    const cursor = displayCursor(app.core.picker_cursor, total_count, app.core.modal.mode == .search);
    header(
        theme.focus,
        if (app.core.picker_replace) icons.instrument ++ "  REPLACE INSTRUMENT" else icons.instrument ++ "  INSERT INSTRUMENT",
        app.core.pickerTargetName(),
        if (app.core.picker_replace) "Keeps notes when instrument types match" else "",
        total_count,
        filter,
    );
    zgui.spacing();
    // Single column: `j`/`k` move the shared picker cursor by a flat +/-1,
    // same as the TUI's list - a multi-column card grid would make "down"
    // jump sideways instead.
    const width = overlayWidth();
    if (items.len > 0) groupHeader("internal", "");
    for (items, 0..) |entry, i| {
        var id_buf: [48]u8 = undefined;
        const id = std.fmt.bufPrintZ(&id_buf, "instrument-card-{d}", .{i}) catch continue;
        const accent = switch (entry.kind) {
            .poly_synth => theme.focus,
            .sampler, .soundfont, .acoustic => theme.audio,
            .drum_machine => theme.rhythm,
            .slicer => theme.audio,
            else => theme.focus,
        };
        if (drawCard(id, entry.label, entry.description, accent, i, cursor, width, filter)) {
            selectInstrument(app, i, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds);
            return;
        }
    }
    if (!beginExternalGroup(app, "instruments", items.len, external_count, filter.len > 0)) return;
    var clipper = zgui.ListClipper.init();
    clipper.begin(@intCast(external_count), card_pitch);
    defer clipper.end();
    if (cursor >= items.len and cursor < total_count)
        clipper.includeItemsByIndex(@intCast(cursor - items.len), @intCast(cursor - items.len + 1));
    while (clipper.step()) {
        for (@intCast(clipper.DisplayStart)..@intCast(clipper.DisplayEnd)) |external_i| {
            const plugin = app.core.filteredInstrumentPluginAt(external_i).?;
            var id_buf: [48]u8 = undefined;
            const id = std.fmt.bufPrintZ(&id_buf, "instrument-plugin-card-{d}", .{external_i}) catch continue;
            var desc_buf: [128]u8 = undefined;
            const format = ws.plugin_catalog.formatLabel(plugin.format);
            const desc = std.fmt.bufPrint(&desc_buf, "{s}  |  {s}", .{ format, plugin.vendor }) catch format;
            const ordinal = items.len + external_i;
            const clicked = drawCard(id, plugin.name, desc, theme.focus, ordinal, cursor, width, filter);
            if (clicked) {
                selectInstrument(app, ordinal, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds);
                return;
            }
        }
    }
}

pub fn drawFx(app: anytype) void {
    var kinds_buf: [spectrum_ed.picker_kinds.len]ws.FxKind = undefined;
    const kinds = spectrum_ed.filteredPickerKinds(&app.core, &kinds_buf);
    const filter = spectrum_ed.activeFilter(&app.core);
    const available = overlayWidth();
    const count = kinds.len;
    const external_count = spectrum_ed.externalPickerCount(&app.core);
    const total_count = count + external_count;
    const searching = app.core.modal.mode == .search;
    const cursor = displayCursor(app.core.fx_picker_cursor, total_count, searching);
    if (!searching and total_count > 0) app.core.fx_picker_cursor = cursor;
    header(theme.focus, icons.eq ++ "  INSERT EFFECT", app.core.pickerTargetName(), "", total_count, filter);
    zgui.spacing();
    // Single column, matching the TUI list's flat j/k stepping - see
    // drawInstrument's comment above.
    const width = available;
    if (count > 0) groupHeader("internal", "");
    for (0..count) |i| {
        const kind = kinds[i];
        var id_buf: [48]u8 = undefined;
        const id = std.fmt.bufPrintZ(&id_buf, "fx-picker-card-{d}", .{i}) catch continue;
        var desc_buf: [96]u8 = undefined;
        const desc = std.fmt.bufPrint(&desc_buf, "{s}  |  {s}", .{ spectrum_ed.pickerCategory(kind), spectrum_ed.pickerDescription(kind) }) catch spectrum_ed.pickerDescription(kind);
        if (drawCard(id, spectrum_ed.unitLabel(kind), desc, fxAccent(kind), i, cursor, width, filter)) {
            app.core.clickFxPickerItem(i, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds);
            return;
        }
    }
    if (!beginExternalGroup(app, "effects", count, external_count, filter.len > 0)) return;
    var clipper = zgui.ListClipper.init();
    clipper.begin(@intCast(external_count), card_pitch);
    defer clipper.end();
    if (cursor >= count and cursor < total_count)
        clipper.includeItemsByIndex(@intCast(cursor - count), @intCast(cursor - count + 1));
    while (clipper.step()) {
        for (@intCast(clipper.DisplayStart)..@intCast(clipper.DisplayEnd)) |external_i| {
            const plugin = spectrum_ed.externalPickerAt(&app.core, external_i).?;
            var id_buf: [48]u8 = undefined;
            const id = std.fmt.bufPrintZ(&id_buf, "fx-plugin-card-{d}", .{external_i}) catch continue;
            var desc_buf: [128]u8 = undefined;
            const format = ws.plugin_catalog.formatLabel(plugin.format);
            const desc = std.fmt.bufPrint(&desc_buf, "{s}  |  {s}", .{ format, plugin.vendor }) catch format;
            const ordinal = count + external_i;
            const clicked = drawCard(id, plugin.name, desc, theme.focus, ordinal, cursor, width, filter);
            if (clicked) {
                app.core.clickFxPickerItem(ordinal, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds);
                return;
            }
        }
    }
}

fn emptyPluginLabel(comptime noun: []const u8, internal_count: usize, filtered: bool) []const u8 {
    if (!filtered) return "No external " ++ noun ++ " found";
    if (internal_count == 0) return "No " ++ noun ++ " match this filter";
    return "No external " ++ noun ++ " match this filter";
}

test "picker empty results distinguish filtered plugins from an empty catalog" {
    try std.testing.expectEqualStrings("No external effects found", emptyPluginLabel("effects", 12, false));
    try std.testing.expectEqualStrings("No external instruments match this filter", emptyPluginLabel("instruments", 1, true));
    try std.testing.expectEqualStrings("No effects match this filter", emptyPluginLabel("effects", 0, true));
}

/// Keep rescan available even when a search has hidden every plugin.
fn beginExternalGroup(app: anytype, comptime noun: []const u8, internal_count: usize, external_count: usize, filtered: bool) bool {
    if (internal_count > 0) zgui.spacing();
    if (external_count == 0) {
        zgui.alignTextToFramePadding();
        zgui.textColored(theme.fg2, "{s}", .{emptyPluginLabel(noun, internal_count, filtered)});
    } else {
        groupHeader("external", "CLAP / VST3");
    }
    drawPluginScanButton(app);
    return external_count > 0;
}

fn drawPluginScanButton(app: anytype) void {
    zgui.sameLine(.{ .spacing = 14 });
    if (app.pluginScanProgress()) |progress| {
        zgui.progressBar(.{ .fraction = progress.fraction, .w = 150, .overlay = progress.label });
    } else if (widgets.iconButton(icons.rescan ++ "##external-plugins", "Rescan external plugins")) {
        app.startPluginScan();
    }
}

const fxAccent = style.fxKindAccent;

/// Width of a card's left accent bar.
const accent_bar_w: f32 = 4;
const card_pitch: f32 = 60;

fn drawCard(id: [:0]const u8, label: []const u8, desc: ?[]const u8, accent: [4]f32, ordinal: usize, cursor: usize, width: f32, filter: []const u8) bool {
    const selected = ordinal == cursor;
    const height: f32 = if (desc == null) 26 else 52;
    const origin = zgui.getCursorScreenPos();
    const clicked = zgui.invisibleButton(id, .{ .w = width, .h = height });
    // Every card offers its label to the clipboard, not just the plugin rows
    // that used to ask for it at the call site.
    widgets.copyContext(label);
    if (selected) noteFocusRow(ordinal, origin[1], height);
    if (!zgui.isItemVisible()) return clicked;
    const hovered = zgui.isItemHovered(.{});
    const draw_list = zgui.getWindowDrawList();
    rowSurface(draw_list, origin, .{ width, height }, selected, hovered, accent);
    const text_y = if (desc == null) (height - zgui.getTextLineHeight()) * 0.5 else style.space_sm;
    const text_w = width - 2 * style.space_md;
    drawRowText(draw_list, .{ origin[0] + style.space_md, origin[1] + text_y }, text_w, label, filter, if (selected) theme.fg0 else theme.fg1);
    if (desc) |text| {
        const ink = if (selected or hovered) theme.fg2 else theme.fg3;
        drawRowText(draw_list, .{ origin[0] + style.space_md, origin[1] + 29 }, text_w, text, "", ink);
    }
    return clicked;
}

/// Clipped lists require a fixed row height. Keep both ends of a long name
/// (particularly take numbers and file extensions) and show it all on hover.
pub fn drawRowText(draw_list: zgui.DrawList, origin: [2]f32, width: f32, text: []const u8, filter: []const u8, ink: [4]f32) void {
    var buf: [512]u8 = undefined;
    const shown = fitRowText(text, width, &buf, textWidth);
    drawFuzzyLabel(draw_list, origin, shown, filter, ink);
    if (shown.ptr != text.ptr and zgui.isItemHovered(.{ .for_tooltip = true }) and zgui.beginTooltip()) {
        zgui.pushTextWrapPos(32 * zgui.getFontSize());
        zgui.textUnformatted(text);
        zgui.popTextWrapPos();
        zgui.endTooltip();
    }
}

fn textWidth(text: []const u8) f32 {
    return zgui.calcTextSize(text, .{})[0];
}

const ellipsis = "…";

fn fitRowText(text: []const u8, width: f32, buf: []u8, comptime measure: fn ([]const u8) f32) []const u8 {
    if (measure(text) <= width) return text;
    if (buf.len < ellipsis.len or measure(ellipsis) > width) return "";
    var lo: usize = 0;
    var hi: usize = @min(text.len -| 1, buf.len - ellipsis.len);
    while (lo < hi) {
        const keep = lo + (hi - lo + 1) / 2;
        if (measure(rowEnds(text, keep, buf)) <= width) lo = keep else hi = keep - 1;
    }
    return rowEnds(text, lo, buf);
}

fn rowEnds(text: []const u8, keep: usize, buf: []u8) []const u8 {
    var left = keep / 2;
    var right = text.len - (keep - left);
    // Move either cut off a UTF-8 continuation byte, towards the kept end.
    while (left > 0 and text[left] & 0xc0 == 0x80) left -= 1;
    while (right < text.len and text[right] & 0xc0 == 0x80) right += 1;
    @memcpy(buf[0..left], text[0..left]);
    @memcpy(buf[left..][0..ellipsis.len], ellipsis);
    @memcpy(buf[left + ellipsis.len ..][0 .. text.len - right], text[right..]);
    return buf[0 .. left + ellipsis.len + (text.len - right)];
}

test "picker row text keeps file extensions and complete UTF-8 characters inside the row" {
    const measure = struct {
        fn width(text: []const u8) f32 {
            return @floatFromInt(std.unicode.utf8CountCodepoints(text) catch unreachable);
        }
    }.width;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("demo.wsj", fitRowText("demo.wsj", 8, &buf, measure));
    try std.testing.expectEqualStrings("take…3.wsj", fitRowText("take-number-03.wsj", 10, &buf, measure));
    try std.testing.expectEqualStrings("pré….sf2", fitRowText("préfixe-très-long.sf2", 8, &buf, measure));
    try std.testing.expectEqualStrings("…", fitRowText("name", 1, &buf, measure));
    try std.testing.expectEqualStrings("", fitRowText("name", 0, &buf, measure));
    try std.testing.expectEqualStrings("ab…yz", fitRowText("abcdefghijklmnopqrstuvwxyz", 10, buf[0..7], measure));
}

/// matchPositions also marks a partial prefix. The browser keeps unrelated
/// files visible, and picker entries can match on metadata alone.
fn labelHighlights(filter: []const u8, label: []const u8, positions: []bool) bool {
    if (filter.len == 0 or label.len > positions.len or !fuzzy.matches(filter, label)) return false;
    fuzzy.matchPositions(filter, label, positions);
    return true;
}

test "picker highlights only complete fuzzy matches in a displayed label" {
    var positions: [32]bool = undefined;
    try std.testing.expect(!labelHighlights("01", "take 02.wsj", &positions));
    try std.testing.expect(!labelHighlights("sy", "Sampler", &positions));
    try std.testing.expect(!labelHighlights("", "Synth", &positions));
    try std.testing.expect(labelHighlights("t01", "Take 01.wsj", &positions));
    try std.testing.expect(positions[0] and positions[5] and positions[6] and !positions[1]);
}

/// Paint `label`, tinting the bytes the `/` filter matched - the GUI's
/// answer to the TUI's reverse-video match highlight (tui/views/browser.zig),
/// off the same `ui/fuzzy.zig` positions. Shared with the file browser.
pub fn drawFuzzyLabel(draw_list: anytype, origin: [2]f32, label: []const u8, filter: []const u8, base: [4]f32) void {
    var positions: [256]bool = undefined;
    if (!labelHighlights(filter, label, &positions)) {
        draw_list.addText(origin, color(base), "{s}", .{label});
        return;
    }
    var x = origin[0];
    var start: usize = 0;
    while (start < label.len) {
        const matched = positions[start];
        var end = start + 1;
        while (end < label.len and positions[end] == matched) : (end += 1) {}
        const run = label[start..end];
        draw_list.addText(.{ x, origin[1] }, color(if (matched) theme.focus else base), "{s}", .{run});
        x += zgui.calcTextSize(run, .{})[0];
        start = end;
    }
}

pub fn drawPreset(app: anytype) void {
    var rows_buf: [preset_ed.max_display_rows]preset_ed.DisplayRow = undefined;
    const rows = preset_ed.buildDisplayRows(&app.core, &rows_buf);
    const count = preset_ed.entryCountOf(rows);
    const cursor = displayCursor(app.core.preset_picker_cursor, count, app.core.modal.mode == .search);
    const kind_accent = switch (app.core.preset_picker_kind) {
        .synth => theme.focus,
        .drum, .drum_hit => theme.rhythm,
        .soundfont, .acoustic => theme.audio,
    };
    // The kind already picks the accent; it picks the glyph the same way, so
    // a preset list says what it is a list of before its title is read.
    const kind_icon = switch (app.core.preset_picker_kind) {
        .synth => icons.synth,
        .drum, .drum_hit => icons.drum,
        .soundfont, .acoustic => icons.soundfont,
    };
    const filter = preset_ed.activeFilter(&app.core);
    var title_buf: [64]u8 = undefined;
    const kind = app.core.preset_picker_kind;
    const title = if (kind == .drum_hit)
        std.fmt.bufPrint(&title_buf, "{s}  {s}  Pad {d}", .{ kind_icon, kind.label(), app.core.browser_purpose.load_pad + 1 }) catch kind.label()
    else
        std.fmt.bufPrint(&title_buf, "{s}  {s}", .{ kind_icon, kind.label() }) catch kind.label();
    header(kind_accent, title, app.core.pickerTargetName(), if (kind == .drum_hit) "Shift-click to audition, click to load, Tab to load and advance a pad" else "", count, filter);
    zgui.spacing();
    if (count == 0) {
        emptyRow(filter.len > 0, filter, "No presets");
        return;
    }
    var ordinal: usize = 0;
    for (rows, 0..) |row, row_index| switch (row) {
        .header => |section| {
            if (row_index > 0) zgui.spacing();
            groupHeader(section, "");
        },
        .entry => |entry| {
            var id_buf: [48]u8 = undefined;
            const id = std.fmt.bufPrintZ(&id_buf, "preset-card-{d}", .{row_index}) catch continue;
            // Soundfont entries carry no author text (no user/factory split
            // for presets inside a loaded font) - show the program number
            // in that slot instead, formatted here since it only needs to
            // live for this one draw call.
            var desc_buf: [16]u8 = undefined;
            const desc = if (entry.program) |program|
                std.fmt.bufPrint(&desc_buf, "prog {d}", .{program}) catch entry.author
            else
                entry.author;
            const clicked = drawCard(id, entry.name, if (kind == .drum_hit) null else desc, kind_accent, ordinal, cursor, overlayWidth(), filter);
            if (clicked) {
                app.core.preset_picker_cursor = ordinal;
                if (presetCardAction(zgui.isKeyDown(.mod_shift)) == .audition)
                    preset_ed.auditionSelected(&app.core)
                else
                    app.core.clickPresetPickerItem(ordinal, std.Io.Timestamp.now(app.core.io, .awake).nanoseconds);
                return;
            }
            ordinal += 1;
        },
    };
}

const PresetCardAction = enum { apply, audition };

fn presetCardAction(shift: bool) PresetCardAction {
    return if (shift) .audition else .apply;
}

test "preset card shift-click auditions without applying" {
    try std.testing.expectEqual(PresetCardAction.apply, presetCardAction(false));
    try std.testing.expectEqual(PresetCardAction.audition, presetCardAction(true));
}
