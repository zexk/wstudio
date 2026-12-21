//! Preset-picker view (synth patches / drum kits) + its status bar. The
//! input half and the shared row model live in editors/preset_picker.zig.

const std = @import("std");
const preset_ed = @import("../../ui/editors/preset_picker.zig");
const style = @import("../style.zig");
const icons = @import("../../ui/icons.zig");

const rst = style.rst;
const bold = style.bold;
const dim = style.dim;
const acc = style.acc;
const sel = style.sel;
const yel = style.yel;
const endLine = style.endLine;

pub fn drawPresetPicker(app: anytype, w: *std.Io.Writer, rows: usize) !void {
    var buf: [preset_ed.max_display_rows]preset_ed.DisplayRow = undefined;
    const rows_list = preset_ed.buildDisplayRows(app, &buf);
    const count = preset_ed.entryCountOf(rows_list);

    try w.writeByte(' ');
    // Same glyph the tracks view marks the instrument with, so a preset
    // list and the row it will land on read as the same kind.
    const kind_icon: []const u8 = switch (app.preset_picker_kind) {
        .synth => icons.synth,
        .drum, .drum_hit => icons.drum,
        .soundfont, .acoustic => icons.soundfont,
    };
    if (icons.font_installed) {
        try w.writeAll(kind_icon);
        try w.writeByte(' ');
    }
    try w.writeAll(bold);
    try w.writeAll(app.preset_picker_kind.label());
    if (app.preset_picker_kind == .drum_hit) try w.print("  Pad {d}", .{app.browser_purpose.load_pad + 1});
    try w.writeAll(rst ++ acc);
    try w.print("  \"{s}\"", .{app.pickerTargetName()});
    try w.writeAll(rst ++ dim);
    try w.print("  {d} match{s}", .{ count, if (count == 1) "" else "es" });
    const filter = preset_ed.activeFilter(app);
    if (filter.len > 0) {
        try w.writeAll(rst ++ yel);
        try w.print("  /{s}", .{filter});
    }
    try w.writeAll(rst);
    try endLine(w);
    try endLine(w);

    // Scroll clamp keyed on the cursor entry's display row (headers count
    // too) - same "clamped at draw" convention the automation param picker
    // uses, including its rows-|5 budget (2-row preamble + 3-row footer).
    var cursor_row: usize = 0;
    var n: usize = 0;
    for (rows_list, 0..) |r, ri| {
        switch (r) {
            .entry => {
                // zig fmt: off
                if (n == app.preset_picker_cursor) { cursor_row = ri; break; }
                // zig fmt: on
                n += 1;
            },
            .header => {},
        }
    }
    const vis_rows: usize = rows -| 6;
    if (cursor_row < app.preset_picker_scroll) app.preset_picker_scroll = cursor_row;
    if (vis_rows > 0 and cursor_row >= app.preset_picker_scroll + vis_rows)
        app.preset_picker_scroll = cursor_row - vis_rows + 1;
    if (app.preset_picker_scroll >= rows_list.len) app.preset_picker_scroll = 0;
    const scroll = app.preset_picker_scroll;
    const last_visible = @min(rows_list.len, scroll + vis_rows);

    // Entry ordinal at the top of the visible window, for selection marks.
    var ord: usize = 0;
    for (rows_list[0..scroll]) |r| {
        if (r == .entry) ord += 1;
    }

    for (rows_list[scroll..last_visible]) |r| {
        switch (r) {
            .header => |name| {
                try w.writeAll(dim ++ bold);
                try w.print(" {s}", .{name});
                try w.writeAll(rst);
                try endLine(w);
            },
            .entry => |e| {
                const is_sel = ord == app.preset_picker_cursor;
                ord += 1;
                if (is_sel) try w.writeAll(sel);
                try w.writeAll(if (is_sel) "  > " else "    ");
                try style.writeHighlighted(w, e.name, filter, if (is_sel) bold else sel, if (is_sel) sel else "", 18);
                if (!is_sel) try w.writeAll(dim);
                // Kits list flat (no category headers), so the category
                // rides the row instead.
                if (app.preset_picker_kind == .drum) try w.print(" {s: <11}", .{e.category});
                try w.writeByte(' ');
                // Soundfont entries carry no genre tags - print the program
                // number instead, same slot writeGenreTags would use.
                if (app.preset_picker_kind == .soundfont) {
                    if (e.program) |program| try w.print("prog {d}", .{program});
                } else {
                    try preset_ed.writeGenreTags(w, e.tags);
                }
                try w.writeAll(rst);
                try endLine(w);
            },
        }
    }
    if (count == 0) {
        try w.writeAll(dim);
        if (filter.len > 0)
            try w.print("    no match for /{s}", .{filter})
        else
            try w.writeAll("    NO PRESETS");
        try w.writeAll(rst);
        try endLine(w);
    }

    const printed = (last_visible - scroll) + @intFromBool(count == 0);
    const used = 2 + printed;
    for (used..@max(used, rows -| 4)) |_| try endLine(w);
}
