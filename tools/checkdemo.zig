//! Load the example song and report its version. Wired into `zig build test`
//! because loads pin to one exact `file_version`, so a format bump otherwise
//! ships an example the build cannot open at all, and nothing in the Zig test
//! suite reaches a file outside the module root.

const std = @import("std");
const ws = @import("wstudio");

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.skip();
    const path = args.next() orelse "demos/night-ferry.wsj";

    var session = ws.persist.load(init.gpa, init.io, path) catch |err| {
        var buf: [256]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(init.io, &buf);
        try stderr.interface.print(
            "{s}: {t} (this build reads file_version {d} only; see FORMAT.md, Converting across a bump)\n",
            .{ path, err, ws.persist.file_version },
        );
        try stderr.interface.flush();
        return err;
    };
    session.deinit();
}
