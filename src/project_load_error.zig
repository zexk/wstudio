const std = @import("std");
const persist_load = @import("persist/load.zig");
const persist_types = @import("persist/types.zig");

const releases = "https://github.com/zexk/wstudio/releases/tag/";

fn versionMismatch(writer: *std.Io.Writer, path: []const u8, version: u32, current: u32) !void {
    if (version > current) return writer.print(
        "Newer format {d} (this build reads {d}). Get rolling or the matching build at " ++ releases ++ "rolling. Keep '{s}' unchanged.",
        .{ version, current, path },
    );
    if (version < 82) {
        if (version == 0)
            try writer.writeAll("Legacy project")
        else
            try writer.print("Format {d}", .{version});
        return writer.print(
            " predates convert. Open '{s}' in the original build and run :bounce mix.wav. Keep the project and its samples.",
            .{path},
        );
    }

    // Avoid suggesting a shell command that would expand part of a filename.
    const copy = std.mem.indexOfAny(u8, path, "\"$\x60!%\r\n") != null;
    if (copy) try writer.writeAll("Copy the project to song.wsj. ");

    // Format 82 had a converter but never had rolling archives.
    if (version == 82)
        try writer.writeAll("Build commit 4a6611339a1e for format 82 and run ")
    else
        try writer.print("Download format-{d} and run ", .{version});
    try writer.print(
        "wstudio convert \"{s}\" song.json. In this build ({d}), run wstudio convert song.json new.wsj. ",
        .{ if (copy) "song.wsj" else path, current },
    );
    if (version == 82)
        try writer.writeAll("See FORMAT.md.")
    else
        try writer.print(releases ++ "format-{d}", .{version});
}

pub fn write(writer: *std.Io.Writer, path: []const u8, err: anyerror, details: *const persist_load.LoadDetails) !void {
    switch (err) {
        error.UnsupportedVersion => try versionMismatch(writer, path, details.version, persist_types.file_version),
        error.CorruptProjectFile => try writer.print(
            "cannot open project '{s}': file is corrupt or incomplete. Restore '{s}~' or another backup.",
            .{ path, path },
        ),
        error.FileNotFound => try writer.print(
            "cannot open project '{s}': file not found. Check the path.",
            .{path},
        ),
        error.AccessDenied => try writer.print(
            "cannot open project '{s}': permission denied. Check file permissions.",
            .{path},
        ),
        else => try writer.print(
            "cannot open project '{s}': {s}. Keep the source file unchanged and check its path and permissions.",
            .{ path, @errorName(err) },
        ),
    }
}

pub fn message(buf: []u8, path: []const u8, err: anyerror, details: *const persist_load.LoadDetails) []const u8 {
    var writer = std.Io.Writer.fixed(buf);
    write(&writer, path, err, details) catch {};
    return writer.buffered();
}

test "format version recovery names the archived converter and both commands" {
    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try versionMismatch(&writer, "old song.wsj", 83, 84);
    for ([_][]const u8{
        releases ++ "format-83",
        "wstudio convert \"old song.wsj\" song.json",
        "wstudio convert song.json new.wsj",
    }) |part| try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), part) != null);
}

test "format version recovery never expands a shell expression in a filename" {
    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try versionMismatch(&writer, "$HOME.wsj", 83, 84);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "$HOME") == null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "wstudio convert \"song.wsj\"") != null);
}

test "format version recovery distinguishes newer, pre-rolling and legacy projects" {
    var buf: [512]u8 = undefined;
    for ([_]struct { version: u32, hint: []const u8 }{
        .{ .version = persist_types.file_version + 1, .hint = releases ++ "rolling" },
        .{ .version = 82, .hint = "4a6611339a1e" },
        .{ .version = 81, .hint = ":bounce mix.wav" },
        .{ .version = 0, .hint = "Legacy project" },
    }) |case| {
        const text = message(&buf, "song.wsj", error.UnsupportedVersion, &.{ .version = case.version });
        try std.testing.expect(std.mem.indexOf(u8, text, case.hint) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "releases/tag/format-") == null);
    }
}

test "project load errors name the file and recovery" {
    var actual_buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "cannot open project 'song.wsj': file is corrupt or incomplete. Restore 'song.wsj~' or another backup.",
        message(&actual_buf, "song.wsj", error.CorruptProjectFile, &.{}),
    );
}
