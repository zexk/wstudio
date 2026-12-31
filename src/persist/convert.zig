//! A .wsj project as field-named JSON and back, to carry a project across a
//! `file_version` bump: the build that wrote the file exports it, the build
//! after the bump imports it. See FORMAT.md, "Converting across a bump".

const std = @import("std");
const persist_types = @import("types.zig");
const persist_bin = @import("bin.zig");
const persist_load = @import("load.zig");
const Snapshot = persist_types.Snapshot;
const file_version = persist_types.file_version;

/// A fixup for a change a plain re-parse cannot absorb: a renamed field or
/// enum tag, or a value whose meaning changed. Added fields need none (import
/// fills them from their defaults) and neither do removed ones (import drops
/// them and reports it). `apply` edits the snapshot object of a file at
/// version `from` into the shape of version `from + 1`.
const Migration = struct {
    from: u32,
    apply: *const fn (arena: std.mem.Allocator, snapshot: *std.json.Value) anyerror!void,
};

/// Ascending by `from`. Entries older than the oldest export anyone still
/// holds can be deleted.
const migrations = [_]Migration{};

/// The whole JSON document. The audio cache section rides along verbatim,
/// so every `audio_cache` offset in the snapshot stays valid on import.
const Doc = struct {
    snapshot: Snapshot,
    audio: []const u8,
};

pub fn isWsj(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, &persist_types.bundle_magic);
}

/// Write `wsj`, a complete .wsj file of this build's version, as JSON.
pub fn toJson(gpa: std.mem.Allocator, wsj: []const u8, out: *std.Io.Writer) !void {
    return toJsonWithDetails(gpa, wsj, out, null);
}

pub fn toJsonWithDetails(gpa: std.mem.Allocator, wsj: []const u8, out: *std.Io.Writer, details: ?*persist_load.LoadDetails) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const snap_offset: usize = @intCast(try persist_load.bundleSnapOffset(wsj));
    const snap = try persist_load.decodeSnapshot(aa, wsj[snap_offset..], details);

    const audio = wsj[persist_types.bundle_header_len..snap_offset];
    const encoder = std.base64.standard.Encoder;
    const audio_b64 = try aa.alloc(u8, encoder.calcSize(audio.len));
    _ = encoder.encode(audio_b64, audio);

    try std.json.Stringify.value(Doc{ .snapshot = snap, .audio = audio_b64 }, .{ .whitespace = .indent_1 }, out);
    try out.writeByte('\n');
}

pub const Imported = struct {
    /// JSON paths the snapshot types no longer have, dropped on import.
    /// A renamed field shows up here, and lands at its default unless a
    /// `Migration` moved it.
    dropped: []const []const u8,
    /// The rendered audio survives conversion, but frozen_state is a nested
    /// binary project. Editing its source still needs the old reader.
    frozen_source_version: ?u32 = null,
};

/// Write `json`, a `toJson` export from this or an older version, as a .wsj
/// of this build's version. `arena` owns the returned paths.
pub fn fromJson(arena: std.mem.Allocator, json: []const u8, out: *std.Io.Writer) !Imported {
    // Numbers stay as their source text, so each one is parsed once, straight
    // into its field's own type: an f32 detoured through an f64 can round
    // differently.
    var root = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{ .parse_numbers = false });
    if (root != .object) return error.NotAProjectExport;
    const snap_value = root.object.getPtr("snapshot") orelse return error.NotAProjectExport;
    const audio_value = root.object.get("audio") orelse return error.NotAProjectExport;
    if (snap_value.* != .object or audio_value != .string) return error.NotAProjectExport;

    const version_value = snap_value.object.get("version") orelse return error.NotAProjectExport;
    if (version_value != .number_string) return error.NotAProjectExport;
    const version = std.fmt.parseInt(u32, version_value.number_string, 10) catch return error.NotAProjectExport;
    if (version > file_version) return error.UnsupportedVersion;
    for (migrations) |m| {
        if (m.from >= version and m.from < file_version) try m.apply(arena, snap_value);
    }
    const current = try std.fmt.allocPrint(arena, "{d}", .{file_version});
    try snap_value.object.put(arena, "version", .{ .number_string = current });

    var dropped: std.ArrayList([]const u8) = .empty;
    try collectUnknown(Snapshot, arena, snap_value.*, "snapshot", &dropped);
    const snap = try std.json.parseFromValueLeaky(Snapshot, arena, snap_value.*, .{ .ignore_unknown_fields = true });

    const decoder = std.base64.standard.Decoder;
    const audio = try arena.alloc(u8, try decoder.calcSizeForSlice(audio_value.string));
    try decoder.decode(audio, audio_value.string);

    var offset_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &offset_bytes, persist_types.bundle_header_len + audio.len, .little);
    try out.writeAll(&persist_types.bundle_magic);
    try out.writeAll(&offset_bytes);
    try out.writeAll(audio);
    try persist_bin.encodeCompressed(arena, out, snap);
    if (version < file_version) {
        for (snap.racks) |rack| {
            if (rack.frozen_state.len != 0) return .{ .dropped = dropped.items, .frozen_source_version = version };
        }
    }
    return .{ .dropped = dropped.items };
}

/// Every object key under `value` that `T` has no field for, as a path.
fn collectUnknown(comptime T: type, arena: std.mem.Allocator, value: std.json.Value, path: []const u8, out: *std.ArrayList([]const u8)) !void {
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (value != .object) return;
            var it = value.object.iterator();
            while (it.next()) |entry| {
                var known = false;
                inline for (s.fields) |f| {
                    if (std.mem.eql(u8, f.name, entry.key_ptr.*)) known = true;
                }
                if (!known) try out.append(arena, try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, entry.key_ptr.* }));
            }
            inline for (s.fields) |f| {
                if (value.object.get(f.name)) |child| {
                    try collectUnknown(f.type, arena, child, try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, f.name }), out);
                }
            }
        },
        .@"union" => |u| {
            if (value != .object) return;
            inline for (u.fields) |f| {
                if (value.object.get(f.name)) |child| {
                    try collectUnknown(f.type, arena, child, try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, f.name }), out);
                }
            }
        },
        .optional => |o| try collectUnknown(o.child, arena, value, path, out),
        .pointer => |p| if (p.size == .slice and p.child != u8 and value == .array) {
            for (value.array.items, 0..) |item, i| {
                try collectUnknown(p.child, arena, item, try std.fmt.allocPrint(arena, "{s}[{d}]", .{ path, i }), out);
            }
        },
        .array => |a| if (a.child != u8 and value == .array) {
            for (value.array.items, 0..) |item, i| {
                try collectUnknown(a.child, arena, item, try std.fmt.allocPrint(arena, "{s}[{d}]", .{ path, i }), out);
            }
        },
        else => {},
    }
}
