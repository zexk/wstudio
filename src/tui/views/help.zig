//! Help view (scrollable command/keybinding reference). The content model -
//! sections, text build, scroll targets, search - lives in ui/help.zig;
//! this file only renders a scroll window of it.

const std = @import("std");
const cmd_mod = @import("../../ui/cmd.zig");
const config_mod = @import("../../config.zig");
const help_model = @import("../../ui/help.zig");
const style = @import("../style.zig");
const icons = @import("../../ui/icons.zig");

const rst = style.rst;
const bold = style.bold;
const dim = style.dim;
const acc = style.acc;
const sel = style.sel;
const endLine = style.endLine;

const HelpText = help_model.HelpText;
const buildHelp = help_model.buildHelp;

/// Write `line` in full-line reverse video: `sel` up front, re-asserted
/// after every embedded reset so the line's interior styling can't switch
/// the highlight back off partway through. endLine's trailing `rst` closes it.
fn writeHighlighted(w: *std.Io.Writer, line: []const u8) !void {
    try w.writeAll(sel);
    var rest = line;
    while (std.mem.indexOf(u8, rest, rst)) |p| {
        try w.writeAll(rest[0 .. p + rst.len]);
        try w.writeAll(sel);
        rest = rest[p + rst.len ..];
    }
    try w.writeAll(rest);
}

const indent = " " ** 18;

/// Keep scroll and search in logical entries. The terminal may need several
/// rows to show one description, with continuations in the same column.
fn takeRow(rest: *[]const u8, width: usize) []const u8 {
    const raw = rest.*;
    var end = style.columnPrefix(raw, width).bytes;
    if (end < raw.len and raw[end] != ' ') {
        if (std.mem.lastIndexOfScalar(u8, raw[0..end], ' ')) |space| {
            if (space > 0) end = space;
        }
    }
    rest.* = if (end == 0) "" else std.mem.trimStart(u8, raw[end..], " ");
    return raw[0..end];
}

fn pageLength(t: *const HelpText, start: usize, rows: usize, cols: usize, backwards: bool) usize {
    var count: usize = 0;
    var left = rows;
    while (start + count < t.count and left > 0) {
        var rest = t.line(if (backwards) t.count - 1 - count else start + count);
        _ = takeRow(&rest, cols);
        left -= 1;
        while (rest.len > 0) {
            if (left == 0) return @max(count, 1);
            _ = takeRow(&rest, cols -| indent.len);
            left -= 1;
        }
        count += 1;
    }
    return count;
}

/// Renders a scroll window of the help text. `scroll` is clamped in place so
/// the caller's stored offset can never run past the last screenful. `hit`
/// (the last `/` search match, if any) renders reverse-video when in view.
pub fn drawHelp(w: *std.Io.Writer, rows: usize, cols: usize, cmds: []const cmd_mod.Def, keymaps: []const config_mod.Keymap, scroll: *usize, hit: ?usize) !void {
    var t = HelpText{};
    buildHelp(&t, cmds, keymaps);

    const body = rows -| 4; // lines available below the caller's header, above transport/status
    const visible = body -| 1; // one row reserved for the sticky title
    const last_page = pageLength(&t, 0, visible, cols, true);
    const viewport = help_model.viewport(t.count, last_page, scroll);
    const max_scroll = viewport.max_scroll;
    const off = viewport.off;
    const end = off + pageLength(&t, off, visible, cols, false);

    // Sticky title with the section being read and a position indicator.
    // The line one past the top is the anchor: a `{`/`}`/`?` jump parks the
    // scroll on the blank spacer above a section's title.
    try w.writeAll(bold ++ " ");
    try w.writeAll(icons.iconOr(icons.help ++ " ", ""));
    try w.writeAll("HELP" ++ rst);
    if (t.sectionLineAt(@min(off + 1, t.count -| 1))) |s| {
        const title = help_model.sectionTitle(t.line(s));
        const short = std.mem.indexOf(u8, title, "  (") orelse title.len;
        try w.print(acc ++ "  {s}" ++ rst, .{title[0..short]});
    }
    try w.writeAll(dim);
    if (t.count > visible) {
        try w.print("   {d}–{d}/{d}", .{ off + 1, end, t.count });
        if (off < max_scroll) try w.writeAll("  ↓");
        if (off > 0) try w.writeAll("  ↑");
    }
    try endLine(w);

    var left = visible;
    for (off..end) |i| {
        var rest = t.line(i);
        var first = true;
        while (left > 0) {
            if (!first) try w.writeAll(indent ++ dim);
            const part = takeRow(&rest, if (first) cols else cols -| indent.len);
            if (hit == i) try writeHighlighted(w, part) else try w.writeAll(part);
            try endLine(w);
            left -= 1;
            if (rest.len == 0) break;
            first = false;
        }
    }

    // Pad any remaining body rows so short windows don't leave stale content.
    for (0..left) |_| try endLine(w);
}

test "terminal help wraps a search hit without losing the next command or overflowing the frame" {
    const cmds = [_]cmd_mod.Def{
        .{ .name = "long-command-name", .desc = "Preserve complete words when the description has more text than one line can show, including 界 and this last phrase", .run = undefined },
        .{ .name = "next", .desc = "another entry", .run = undefined },
    };
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var scroll: usize = 0;
    try drawHelp(&w, 14, 80, &cmds, &.{}, &scroll, 2);
    const frame = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, frame, "last phrase") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, ":next") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(frame));
    try std.testing.expectEqual(10, std.mem.count(u8, frame, "\r\n"));
    var lines = std.mem.splitSequence(u8, frame, "\r\n");
    while (lines.next()) |line| try std.testing.expect(style.visibleWidth(line) <= 80);
}

test {
    _ = help_model;
}
