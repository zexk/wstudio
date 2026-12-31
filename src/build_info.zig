const std = @import("std");
const ws = @import("wstudio");
const stamp = @import("build_options").build_stamp;

pub const banner = std.fmt.comptimePrint("wstudio {s} (format {d})", .{
    if (stamp.len == 0) ws.version ++ " source" else stamp,
    ws.persist.file_version,
});
