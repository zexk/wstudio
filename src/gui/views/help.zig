//! Help view: the live keyboard/command reference, rendered from
//! `ui/help.zig`'s shared `HelpText` model - the same command table + user
//! keymaps the TUI's drawHelp reads - instead of a hand-kept, easily stale
//! row list. `j/k/d/u`, `{`/`}` and `/` search are already wired generically
//! in `ui/app.zig` (they just move `help_scroll`/`help_search_hit`); this
//! file only has to render the window those fields point at.
//!
//! The scroll offset counts bindings, including one whose description wraps
//! over several lines. Measure and draw with the same wrap width so search
//! hits, section jumps and the last page all use the shared line indices.

const std = @import("std");
const zgui = @import("zgui");
const help_model = @import("../../ui/help.zig");
const widgets = @import("../widgets.zig");
const ansi = @import("../../ui/ansi.zig");
const style = @import("../style.zig");
const icons = @import("../../ui/icons.zig");

const theme = &style.palette;
const color = style.color;

/// Width of the section-nav column, and the x where a key row's description
/// starts (a wider key chip pushes its own description past it).
const nav_w: f32 = 208;
/// Below this workspace width the nav column costs more room than it earns,
/// so the body gets everything (the `{`/`}` jumps still work).
const nav_min_width: f32 = 1100;
const nav_gap: f32 = 10;
const desc_col: f32 = 176;
const row_pad: f32 = 12;
const bar_space: f32 = 12;

pub fn draw(app: anytype) void {
    var t = help_model.HelpText{};
    help_model.buildHelp(&t, app.core.allCmds(), app.core.userKeymapsSlice());
    if (t.count == 0) return;

    const available = zgui.getContentRegionAvail();
    const show_nav = available[0] >= nav_min_width;
    const width = available[0] - bar_space - (if (show_nav) nav_w + nav_gap else 0);
    const line_h = @max(1.0, zgui.getTextLineHeightWithSpacing());
    const body_h = @max(1, available[1]);
    var last = Page{ .room = body_h };
    while (last.count < t.count) {
        var buf: [512]u8 = undefined;
        const row = layoutRow(t.line(t.count - 1 - last.count), width, line_h, &buf);
        if (!last.fit(row.h)) break;
    }
    var viewport = help_model.viewport(t.count, last.count, &app.core.help_scroll);

    // The wheel scrolls the same `help_scroll` window `j`/`k` do. Claim it
    // before ImGui can: this body renders a fixed slice of lines rather than
    // the whole text, so an ImGui scrollbar here would slide the slice
    // around under a line counter that knows nothing about it - two scroll
    // positions for one view, and `j` snapping back to the other one.
    if (style.wheel_delta != 0) {
        style.wheel_consumed = true;
        const step: isize = if (style.modDown()) 10 else 3;
        const delta: isize = if (style.wheel_delta > 0) -step else step;
        const next = @as(isize, @intCast(app.core.help_scroll)) + delta;
        app.core.help_scroll = @intCast(std.math.clamp(next, 0, @as(isize, @intCast(viewport.max_scroll))));
        viewport = help_model.viewport(t.count, last.count, &app.core.help_scroll);
    }

    if (show_nav) {
        drawNav(app, &t, t.sectionLineAt(navAnchor(viewport)), body_h, line_h);
        zgui.sameLine(.{ .spacing = nav_gap });
    }
    drawBody(app, &t, viewport, body_h, line_h);
}

/// Jumps put the spacer above a title at the top. On the last page the
/// scroll limit can leave the preceding section there instead.
fn navAnchor(view: help_model.Viewport) usize {
    if (view.off > 0 and view.off == view.max_scroll) return view.end - 1;
    return @min(view.off + 1, view.end - 1);
}

test "help navigation reaches a short final section when its title cannot scroll to the top" {
    var offset: usize = 6;
    try std.testing.expectEqual(7, navAnchor(help_model.viewport(20, 6, &offset)));
    offset = 17;
    try std.testing.expectEqual(19, navAnchor(help_model.viewport(20, 6, &offset)));
    try std.testing.expectEqual(1, navAnchor(help_model.viewport(5, 6, &offset)));
}

const Page = struct {
    room: f32,
    count: usize = 0,

    fn fit(self: *Page, h: f32) bool {
        // Even a single oversized user binding must allow scrolling past it.
        if (self.count > 0 and h > self.room) return false;
        self.room -= h;
        self.count += 1;
        return true;
    }
};

/// Clickable table of contents. Every section the model emits is listed, so
/// what the reference covers is visible at a glance instead of only
/// discoverable by scrolling 500 lines past it.
fn drawNav(app: anytype, t: *const help_model.HelpText, current_section: ?usize, body_h: f32, line_h: f32) void {
    if (!zgui.beginChild("help-nav", .{ .w = nav_w, .h = body_h, .child_flags = .{ .border = true }, .window_flags = .{ .no_scrollbar = true } })) {
        zgui.endChild();
        return;
    }
    const draw_list = zgui.getWindowDrawList();
    const width = zgui.getContentRegionAvail()[0];
    const pad = (line_h - zgui.getTextLineHeight()) / 2;

    var next = t.sectionLineAt(0);
    while (next) |s| : (next = t.nextSectionLine(s)) {
        const origin = zgui.getCursorScreenPos();
        var id_buf: [32]u8 = undefined;
        const id = std.fmt.bufPrintZ(&id_buf, "help-nav-{d}", .{s}) catch continue;
        const clicked = zgui.invisibleButton(id, .{ .w = width, .h = line_h });
        const hovered = zgui.isItemHovered(.{});
        const active = current_section == s;
        if (active or hovered) draw_list.addRectFilled(.{
            .pmin = origin,
            .pmax = .{ origin[0] + width, origin[1] + line_h },
            .col = color(if (active) theme.bg3 else theme.bg2),
            .rounding = style.item_rounding,
        });
        if (active) draw_list.addRectFilled(.{
            .pmin = origin,
            .pmax = .{ origin[0] + 3, origin[1] + line_h },
            .col = color(theme.focus),
        });
        draw_list.addText(
            .{ origin[0] + 10, origin[1] + pad },
            color(if (active) theme.fg0 else theme.fg2),
            "{s}",
            .{navLabel(help_model.sectionTitle(t.line(s)))},
        );
        // The spacer above the title, matching `scrollForSection`, so a
        // clicked section reads the same as one `?` jumped to.
        if (clicked) app.core.help_scroll = s -| 1;
    }
    zgui.endChild();
}

fn drawBody(app: anytype, t: *const help_model.HelpText, viewport: help_model.Viewport, body_h: f32, line_h: f32) void {
    if (!zgui.beginChild("help-reference-body", .{
        .w = 0,
        .h = body_h,
        .window_flags = .{ .no_scrollbar = true, .no_scroll_with_mouse = true },
    })) {
        zgui.endChild();
        return;
    }
    const draw_list = zgui.getWindowDrawList();
    const origin = zgui.getCursorScreenPos();
    const width = zgui.getContentRegionAvail()[0];
    var shown = viewport;
    var page = Page{ .room = body_h };
    shown.end = viewport.off;
    while (shown.end < t.count) : (shown.end += 1) {
        const i = shown.end;
        var buf: [512]u8 = undefined;
        const row = layoutRow(t.line(i), width - bar_space, line_h, &buf);
        const y = origin[1] + body_h - page.room;
        if (!page.fit(row.h)) break;
        const hit = if (app.core.help_search_hit) |h| h == i else false;
        drawRow(draw_list, row, .{ origin[0], y }, line_h, hit);
    }
    drawPositionBar(draw_list, origin, width, body_h, t.count, shown);
    zgui.endChild();
}

/// The body paints a fixed slice of the line list, so ImGui's own scrollbar
/// has nothing to measure (and is switched off, see the wheel comment in
/// `draw`). This is the missing "how far in am I" cue drawn by hand.
fn drawPositionBar(draw_list: zgui.DrawList, origin: [2]f32, width: f32, body_h: f32, count: usize, viewport: help_model.Viewport) void {
    if (viewport.max_scroll == 0) return;
    const total: f32 = @floatFromInt(count);
    const shown: f32 = @floatFromInt(viewport.end - viewport.off);
    const x = origin[0] + width - 6;
    draw_list.addRectFilled(.{
        .pmin = .{ x, origin[1] },
        .pmax = .{ x + 4, origin[1] + body_h },
        .col = color(theme.bg2),
        .rounding = style.item_rounding,
    });
    const thumb_h = @max(24, body_h * shown / total);
    const travel = body_h - thumb_h;
    const y = origin[1] + travel * @as(f32, @floatFromInt(viewport.off)) / @as(f32, @floatFromInt(viewport.max_scroll));
    draw_list.addRectFilled(.{
        .pmin = .{ x, y },
        .pmax = .{ x + 4, y + thumb_h },
        .col = color(theme.focus_soft),
        .rounding = style.item_rounding,
    });
}

const Row = struct {
    kind: enum { section, heading, binding, prose },
    keys: []const u8 = "",
    key_w: f32 = 0,
    text: []const u8,
    indent: f32 = desc_col,
    w: f32,
    h: f32,

    fn wrapWidth(self: Row) f32 {
        return @max(1, self.w - self.indent);
    }
};

fn layoutRow(raw: []const u8, width: f32, line_h: f32, buf: *[512]u8) Row {
    var row = Row{ .kind = .prose, .text = "", .w = width, .h = line_h };
    if (raw.len == 0) return row;

    if (help_model.isSectionLine(raw)) {
        row.kind = .section;
        row.indent = row_pad;
        row.text = help_model.sectionTitle(raw);
    } else if (std.mem.startsWith(u8, raw, ansi.dim)) {
        row.text = std.mem.trimStart(u8, ansi.stripAnsi(raw, buf), " ");
        if (isHeading(row.text)) {
            row.kind = .heading;
            row.indent = row_pad;
        }
    } else {
        const split = std.mem.indexOf(u8, raw, ansi.rst) orelse raw.len;
        row.keys = std.mem.trim(u8, ansi.stripAnsi(raw[0..split], buf[0..64]), " ");
        if (split < raw.len) row.text = std.mem.trimStart(u8, ansi.stripAnsi(raw[split + ansi.rst.len ..], buf[64..]), " ");
        if (row.keys.len > 0) {
            row.kind = .binding;
            row.key_w = zgui.calcTextSize(row.keys, .{})[0];
            row.indent = @max(desc_col, row_pad + row.key_w + 26);
        }
    }
    const text_h = zgui.calcTextSize(row.text, .{ .wrap_width = row.wrapWidth() })[1];
    row.h += @max(0, text_h - zgui.getTextLineHeight());
    return row;
}

fn drawRow(draw_list: zgui.DrawList, row: Row, pos: [2]f32, line_h: f32, hit: bool) void {
    const x = pos[0];
    const y = pos[1];
    const top = y + (line_h - zgui.getTextLineHeight()) / 2;
    if (hit or row.kind == .section) draw_list.addRectFilled(.{
        .pmin = pos,
        .pmax = .{ x + row.w, y + row.h },
        .col = color(if (hit) .{ theme.focus[0], theme.focus[1], theme.focus[2], 0.28 } else theme.bg2),
        .rounding = style.item_rounding,
    });

    switch (row.kind) {
        .section => draw_list.addRectFilled(.{
            .pmin = pos,
            .pmax = .{ x + 3, y + row.h },
            .col = color(theme.focus),
        }),
        .heading => {
            const rule_x = x + row.indent + zgui.calcTextSize(row.text, .{})[0] + 10;
            const mid = y + row.h / 2;
            if (rule_x < x + row.w) draw_list.addLine(.{ .p1 = .{ rule_x, mid }, .p2 = .{ x + row.w, mid }, .col = color(theme.line), .thickness = 1 });
        },
        .binding => {
            draw_list.addRectFilled(.{
                .pmin = .{ x + row_pad, y + 1 },
                .pmax = .{ x + row_pad + row.key_w + 16, y + line_h - 1 },
                .col = color(theme.bg2),
                .rounding = style.item_rounding,
            });
            draw_list.addTextUnformatted(.{ x + row_pad + 8, top }, color(theme.audio), row.keys);
        },
        .prose => {},
    }
    const ink = if (hit) theme.fg0 else switch (row.kind) {
        .section => theme.focus,
        .heading => theme.fg2,
        .binding => theme.fg1,
        .prose => theme.fg3,
    };
    draw_list.addTextExtendedUnformatted(.{ x + row.indent, top }, color(ink), row.text, .{
        .font = null,
        .font_size = zgui.getFontSize(),
        .wrap_width = row.wrapWidth(),
    });
}

test "help pages count whole bindings even when the last description wraps" {
    var last = Page{ .room = 100 };
    try std.testing.expect(last.fit(25));
    try std.testing.expect(last.fit(42));
    try std.testing.expect(last.fit(25));
    try std.testing.expect(!last.fit(25));
    var offset: usize = std.math.maxInt(usize);
    const page = help_model.viewport(20, last.count, &offset);
    try std.testing.expectEqual(@as(usize, 17), page.off);
    try std.testing.expectEqual(@as(usize, 20), page.end);

    var exact = Page{ .room = 67 };
    try std.testing.expect(exact.fit(25) and exact.fit(42));
    try std.testing.expect(!exact.fit(25));
    var tiny = Page{ .room = 15 };
    try std.testing.expect(tiny.fit(42) and !tiny.fit(25));
}

/// Section titles carry a parenthetical gloss ("FX CHAIN  (same chain view
/// for a track...)"); the nav column and header want just the name.
fn shortTitle(title: []const u8) []const u8 {
    const cut = std.mem.indexOf(u8, title, "  (") orelse return title;
    return title[0..cut];
}

/// Nav labels also drop the " EDITOR" suffix - the column is one word wide,
/// and "ACOUSTIC / SOUNDFONT EDITOR" is the one title that overruns it.
fn navLabel(title: []const u8) []const u8 {
    const short = shortTitle(title);
    return if (std.mem.endsWith(u8, short, " EDITOR")) short[0 .. short.len - " EDITOR".len] else short;
}

fn isHeading(text: []const u8) bool {
    for (text) |c| if (std.ascii.isLower(c)) return false;
    return true;
}

test "short titles drop the parenthetical gloss" {
    try std.testing.expectEqualStrings("FX CHAIN", shortTitle("FX CHAIN  (same chain view for a track)"));
    try std.testing.expectEqualStrings("TRACKS", shortTitle("TRACKS"));
}

test "nav labels drop the editor suffix, keep single-word titles" {
    try std.testing.expectEqualStrings("ACOUSTIC / SOUNDFONT", navLabel("ACOUSTIC / SOUNDFONT EDITOR"));
    try std.testing.expectEqualStrings("PIANO ROLL", navLabel("PIANO ROLL"));
    try std.testing.expectEqualStrings("FX CHAIN", navLabel("FX CHAIN  (same chain view for a track)"));
}

test "headings are the all-caps dim rows, prose is not" {
    try std.testing.expect(isHeading("ORGANIZE AND MIX"));
    try std.testing.expect(!isHeading("cells: [x] plain, (x) tuned"));
}
