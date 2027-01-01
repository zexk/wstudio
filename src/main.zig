//! Executable entry point. `wstudio` launches the frontend picked by
//! init.lua's `wstudio.o.preferred_frontend` (default: GUI), `--tui` and
//! `--gui` force one, and `wstudio render` runs the
//! offline pipeline demo: keystrokes -> modal input -> note events ->
//! synth -> compressor -> delay -> reverb, bounced to a WAV.

const std = @import("std");
const builtin = @import("builtin");
const ws = @import("wstudio");
const build_options = @import("build_options");
const build_info = @import("build_info.zig");
const config_mod = @import("config.zig");

/// Restore the terminal (cooked mode, mouse tracking off, alternate screen
/// closed) before handing off to the normal trace printer - otherwise a
/// panic mid-session leaves raw mode + SGR mouse reporting on, so the shell
/// reads garbled and the panic message itself never renders straight.
/// `app.active_terminal` is only set while `App.run`'s raw-mode session is
/// live, so `render`/`--version`/`--help` panics fall straight through.
pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    if (build_options.tui) {
        const app = @import("tui/tui.zig");
        if (app.active_terminal) |t| t.deinit();
    }
    std.debug.print("{s}\n", .{build_info.banner});
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub fn main(init: std.process.Init) void {
    mainInner(init) catch |err| {
        if (err != error.CliReported and err != error.ProjectLoadReported) {
            var stderr_buffer: [256]u8 = undefined;
            var stderr_writer = std.Io.File.stderr().writer(init.io, &stderr_buffer);
            stderr_writer.interface.print("wstudio: {s}\n", .{@errorName(err)}) catch {};
            stderr_writer.interface.flush() catch {};
        }
        std.process.exit(1);
    };
}

fn mainInner(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.skip(); // argv0

    // `-u {path}` (Neovim's own flag name) can appear anywhere in the
    // command line, so it's pulled out in its own pass rather than the
    // simple positional handling below - the rest of argv is collected
    // as-is and dispatched exactly like before `-u` existed.
    var init_override: ?[]const u8 = null;
    var rest: std.ArrayList([]const u8) = .empty;
    defer rest.deinit(init.gpa);
    while (args.next()) |a| {
        if (std.mem.eql(u8, a, "-u")) {
            init_override = args.next() orelse return missingInitArg(init.io);
            continue;
        }
        try rest.append(init.gpa, a);
    }

    if (rest.items.len > 0) {
        const cmd = rest.items[0];
        const path: ?[]const u8 = if (rest.items.len > 1) rest.items[1] else null;
        if (std.mem.eql(u8, cmd, "render")) {
            if (rest.items.len == 1) return renderDemo(init.gpa, init.io);
            if (rest.items.len > 3) return renderUsage(init.io);
            return renderProject(init.gpa, init.io, rest.items[1], if (rest.items.len == 3) rest.items[2] else "bounce.wav");
        }
        if (std.mem.eql(u8, cmd, "render-stems")) {
            if (rest.items.len < 2 or rest.items.len > 3) return renderStemsUsage(init.io);
            return renderProjectStems(init.gpa, init.io, rest.items[1], if (rest.items.len == 3) rest.items[2] else "stems");
        }
        if (std.mem.eql(u8, cmd, "convert")) {
            if (rest.items.len != 3) return convertUsage(init.io);
            return convertProject(init.gpa, init.io, rest.items[1], rest.items[2]);
        }
        if (!validArgCount(cmd, rest.items.len)) return unexpectedArg(init.io, rest.items[validArgLimit(cmd)]);
        if (std.mem.eql(u8, cmd, "clap-scan")) return scanPlugins(init, ws.dsp.clap_scan);
        if (std.mem.eql(u8, cmd, "vst3-scan")) return scanPlugins(init, ws.vst3.scan);
        if (std.mem.eql(u8, cmd, "devices")) return listDevices(init.io);
        if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-v")) return printVersion(init.io);
        if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) return printHelp(init.io);
        if (std.mem.eql(u8, cmd, "--gui")) return runFrontend(init, .gui, init_override, path);
        if (std.mem.eql(u8, cmd, "--tui")) return runFrontend(init, .tui, init_override, path);
        return runPreferred(init, init_override, cmd);
    }
    return runPreferred(init, init_override, null);
}

fn validArgLimit(cmd: []const u8) usize {
    if (std.mem.eql(u8, cmd, "--gui") or std.mem.eql(u8, cmd, "--tui")) return 2;
    return 1;
}

fn validArgCount(cmd: []const u8, count: usize) bool {
    return count <= validArgLimit(cmd);
}

fn unexpectedArg(io: std.Io, arg: []const u8) !void {
    var stderr_buffer: [256]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    try stderr_writer.interface.print("wstudio: unexpected argument: {s}\n", .{arg});
    try stderr_writer.interface.flush();
    return error.CliReported;
}

fn missingInitArg(io: std.Io) !void {
    var stderr_buffer: [64]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    try stderr_writer.interface.print("wstudio: -u requires a path (or NONE)\n", .{});
    try stderr_writer.interface.flush();
    return error.CliReported;
}

/// Launch an explicitly requested frontend, erroring if it was disabled at
/// build time.
fn runFrontend(init: std.process.Init, frontend: config_mod.Frontend, init_override: ?[]const u8, path: ?[]const u8) !void {
    switch (frontend) {
        .gui => if (!build_options.gui) return frontendDisabled(init.io, "GUI"),
        .tui => if (!build_options.tui) return frontendDisabled(init.io, "TUI"),
    }
    var runtime = try config_mod.Runtime.init(frontend);
    defer runtime.deinit();
    runtime.init_override = init_override;
    // A broken init.lua reports (see Runtime.luaError) and falls back to
    // defaults - it must never prevent startup.
    _ = runtime.loadUserConfig(init.io) catch false;
    return startFrontend(init, frontend, path, &runtime);
}

/// No frontend flag: init.lua's `wstudio.o.preferred_frontend` picks the
/// frontend, constrained to what this build carries. The runtime starts
/// provisional on the single-flavor default (config still has to load to
/// read the option), then `setFrontend` corrects it before launch.
fn runPreferred(init: std.process.Init, init_override: ?[]const u8, path: ?[]const u8) !void {
    if (!build_options.tui and !build_options.gui) return frontendDisabled(init.io, "TUI");
    if (!build_options.tui) return runFrontend(init, .gui, init_override, path);
    if (!build_options.gui) return runFrontend(init, .tui, init_override, path);
    var runtime = try config_mod.Runtime.init(.tui);
    defer runtime.deinit();
    runtime.init_override = init_override;
    _ = runtime.loadUserConfig(init.io) catch false;
    const frontend = runtime.config.preferred_frontend;
    runtime.setFrontend(frontend);
    return startFrontend(init, frontend, path, &runtime);
}

/// The `build_options` guards are comptime-known, so a disabled frontend's
/// module is never analyzed (callers already ruled the branch out).
fn startFrontend(init: std.process.Init, frontend: config_mod.Frontend, path: ?[]const u8, runtime: *config_mod.Runtime) !void {
    switch (frontend) {
        .gui => if (build_options.gui) {
            return @import("gui/gui.zig").run(init, path, runtime);
        } else unreachable,
        .tui => if (build_options.tui) {
            const init_path: ?[]u8 = if (path) |p| try dupeInitPath(init.gpa, p) else null;
            defer if (init_path) |p| init.gpa.free(p);
            return @import("tui/tui.zig").run(init.gpa, init.io, init.environ_map, init_path, runtime);
        } else unreachable,
    }
}

fn frontendDisabled(io: std.Io, name: []const u8) !void {
    var stderr_buffer: [128]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    try stderr_writer.interface.print("wstudio: {s} frontend was disabled at build time\n", .{name});
    try stderr_writer.interface.flush();
    return error.CliReported;
}

fn dupeInitPath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return allocator.dupe(u8, path);
}

fn printVersion(io: std.Io) !void {
    var stdout_buffer: [64]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("{s}\n", .{build_info.banner});
    try stdout.flush();
}

fn printHelp(io: std.Io) !void {
    var stdout_buffer: [512]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print(
        "{s} - digital audio workstation\n\n" ++
            "Usage:\n" ++
            "  wstudio [path]      Launch the preferred frontend (wstudio.o.preferred_frontend,\n" ++
            "                      default gui), optionally opening a .wsj project\n" ++
            "  wstudio --tui [path] Launch the TUI, optionally opening a .wsj project\n" ++
            "  wstudio --gui [path] Launch the GUI, optionally opening a .wsj project\n" ++
            "  wstudio render      Render the built-in demo melody to out.wav\n" ++
            "  wstudio render <project.wsj> [output.wav]\n" ++
            "                      Render a saved project (default: bounce.wav)\n" ++
            "  wstudio render-stems <project.wsj> [output-dir]\n" ++
            "                      Render each non-empty track (default: stems/)\n" ++
            "  wstudio convert <input> <output>\n" ++
            "                      .wsj to JSON or JSON to .wsj, across a format bump\n" ++
            "  wstudio clap-scan   List installed CLAP plugin IDs and paths\n" ++
            "  wstudio vst3-scan   List installed VST3 plugin IDs and paths\n" ++
            "  wstudio devices     List audio and live MIDI device IDs\n" ++
            "  wstudio --version   Print the version\n" ++
            "  wstudio --help      Print this message\n\n" ++
            "  -u {{path}}           Load this init.lua instead of the usual search\n" ++
            "                      (~/.config/wstudio/init.lua, then /etc/xdg/wstudio/init.lua);\n" ++
            "                      -u NONE skips loading any config file. May appear\n" ++
            "                      anywhere on the command line.\n",
        .{build_info.banner},
    );
    try stdout.flush();
}

fn listDevices(io: std.Io) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    try ws.device_list.write(&stdout_writer.interface);
    try stdout_writer.interface.flush();
}

/// `--scan-clap`/`--scan-vst3`: one tab-separated line per plugin found on
/// the format's own search path. `scan` is dsp.clap_scan or vst3.scan - the
/// two expose the same searchPaths/Registry surface.
fn scanPlugins(init: std.process.Init, comptime scan: type) !void {
    var paths = try scan.searchPaths(init.gpa, init.environ_map);
    defer scan.freeSearchPaths(init.gpa, &paths);
    var registry = scan.Registry.init(init.gpa);
    defer registry.deinit();
    try registry.scanPaths(init.io, paths.items);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    for (registry.plugins.items) |plugin| {
        try stdout.print("{s}\t{s}\t{s}\n", .{ plugin.id, plugin.name, plugin.path });
    }
    try stdout.flush();
}

fn renderUsage(io: std.Io) !void {
    var stderr_buffer: [128]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    try stderr_writer.interface.writeAll("usage: wstudio render [project.wsj [output.wav]]\n");
    try stderr_writer.interface.flush();
    return error.CliReported;
}

fn renderStemsUsage(io: std.Io) !void {
    var stderr_buffer: [128]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    try stderr_writer.interface.writeAll("usage: wstudio render-stems project.wsj [output-dir]\n");
    try stderr_writer.interface.flush();
    return error.CliReported;
}

fn convertUsage(io: std.Io) !void {
    var stderr_buffer: [128]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    try stderr_writer.interface.writeAll("usage: wstudio convert input.wsj output.json | input.json output.wsj\n");
    try stderr_writer.interface.flush();
    return error.CliReported;
}

fn convertProject(allocator: std.mem.Allocator, io: std.Io, input_path: []const u8, output_path: []const u8) !void {
    var stderr_buffer: [512]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    // A JSON export carries the audio cache as base64, a third larger than
    // the 2 GiB a .wsj may hold.
    const input = try std.Io.Dir.cwd().readFileAlloc(io, input_path, allocator, .limited(3 << 30));
    defer allocator.free(input);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();

    // Through a sibling and a rename, so converting a file onto itself
    // cannot leave it half written.
    var output = try std.Io.Dir.cwd().createFileAtomic(io, output_path, .{ .replace = true });
    defer output.deinit(io);
    {
        var buf: [8192]u8 = undefined;
        var fw = output.file.writer(io, &buf);
        if (ws.persist.convert.isWsj(input)) {
            var details: ws.persist.LoadDetails = .{};
            ws.persist.convert.toJsonWithDetails(allocator, input, &fw.interface, &details) catch |err| {
                try stderr.writeAll("wstudio: ");
                try ws.project_load_error.write(stderr, input_path, err, &details);
                try stderr.writeByte('\n');
                try stderr.flush();
                return error.CliReported;
            };
        } else {
            const imported = ws.persist.convert.fromJson(arena.allocator(), input, &fw.interface) catch |err| {
                switch (err) {
                    error.UnsupportedVersion => try stderr.print("wstudio: '{s}' is a newer JSON export. Get the latest build at https://github.com/zexk/wstudio/releases/tag/rolling\n", .{input_path}),
                    error.NotAProjectExport => try stderr.print("wstudio: '{s}' is not a JSON export from wstudio convert. For a legacy project, open it in the original build and run :bounce mix.wav.\n", .{input_path}),
                    else => try stderr.print("wstudio: {s}: {t}\n", .{ input_path, err }),
                }
                try stderr.flush();
                return error.CliReported;
            };
            if (imported.frozen_source_version) |version| {
                try stderr.print("wstudio: frozen tracks still play, but their sources use format {d}. To edit them, open a copy in the old build, run :unfreeze on each track, save and convert again.\n", .{version});
            }
            for (imported.dropped) |path| try stderr.print("wstudio: dropped {s}, which this version no longer has\n", .{path});
            try stderr.flush();
        }
        try fw.interface.flush();
    }
    try output.file.sync(io);
    try output.replace(io);
}

fn diskQuotaOnSync(_: ?*anyopaque, _: std.Io.File) std.Io.File.SyncError!void {
    return error.DiskQuota;
}

test "in-place conversion keeps the original on a late disk error" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/song.wsj", .{&tmp.sub_path});
    var session = try ws.Session.initDefault(testing.allocator);
    defer session.deinit();
    try ws.persist.save(testing.allocator, &session, testing.io, path);
    var io = testing.io;
    var vtable = io.vtable.*;
    vtable.fileSync = diskQuotaOnSync;
    io.vtable = &vtable;
    try testing.expectError(error.DiskQuota, convertProject(testing.allocator, io, path, path));
    try testing.expect(try ws.persist.isProjectFile(testing.io, path));
}

test "convert leaves an existing .tmp sibling intact when it is the input" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const input = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/song.json.tmp", .{&tmp.sub_path});
    var session = try ws.Session.initDefault(testing.allocator);
    defer session.deinit();
    try ws.persist.save(testing.allocator, &session, testing.io, input);
    try convertProject(testing.allocator, testing.io, input, input[0 .. input.len - ".tmp".len]);
    try testing.expect(try ws.persist.isProjectFile(testing.io, input));
}

test "CLI rendering warns once per unavailable bank and still loads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/bank.wsj", .{&tmp.sub_path});
    {
        var session = try ws.Session.initDefault(std.testing.allocator);
        defer session.deinit();
        try session.setInstrument(0, .acoustic);
        try session.racks.items[0].instrument.acoustic.loadBuiltin(std.testing.io, .harpsichord);
        const other = try session.addTrack("second");
        try session.setInstrument(other, .acoustic);
        try session.racks.items[other].instrument.acoustic.loadBuiltin(std.testing.io, .harpsichord);
        try ws.persist.save(std.testing.allocator, &session, std.testing.io, path);
    }

    // Hide only the library from the CLI, leaving the project and cwd alone.
    var io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.dirOpenDir = struct {
        fn open(ctx: ?*anyopaque, dir: std.Io.Dir, name: []const u8, opts: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
            if (std.mem.eql(u8, std.fs.path.basename(name), "library")) return error.FileNotFound;
            return std.testing.io.vtable.dirOpenDir(ctx, dir, name, opts);
        }
    }.open;
    const Capture = struct {
        var buf: [1024]u8 = undefined;
        var len: usize = 0;

        fn write(ctx: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
            if (file.handle != std.Io.File.stderr().handle)
                return std.testing.io.vtable.fileWritePositional(ctx, file, header, data, splat, offset);
            const bytes = if (header.len > 0) header else data[0];
            const n = @min(buf.len - len, bytes.len);
            @memcpy(buf[len..][0..n], bytes[0..n]);
            len += n;
            return bytes.len;
        }
    };
    vtable.fileWritePositional = Capture.write;
    io.vtable = &vtable;
    Capture.len = 0;
    var loaded = try loadCliProject(std.testing.allocator, io, path);
    defer loaded.deinit();
    try std.testing.expectEqual(0, loaded.racks.items[0].instrument.acoustic.presetCount());
    try std.testing.expectEqualStrings("wstudio: missing acoustic banks: harpsichord\n", Capture.buf[0..Capture.len]);
}

fn loadCliProject(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !ws.Session {
    var stderr_buffer: [512]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    var details: ws.persist.LoadDetails = .{};
    const session = ws.persist.loadWithDetails(allocator, io, path, &details) catch |err| {
        stderr_writer.interface.writeAll("wstudio: ") catch {};
        ws.project_load_error.write(&stderr_writer.interface, path, err, &details) catch {};
        stderr_writer.interface.writeByte('\n') catch {};
        stderr_writer.interface.flush() catch {};
        return error.CliReported;
    };
    var buf: [ws.dsp.builtin_library.id_names.len]u8 = undefined;
    const names = session.missingBankNames(&buf);
    if (names.len != 0) {
        stderr_writer.interface.print("wstudio: missing acoustic banks: {s}\n", .{names}) catch {};
        stderr_writer.interface.flush() catch {};
    }
    return session;
}

fn renderProject(allocator: std.mem.Allocator, io: std.Io, project_path: []const u8, output_path: []const u8) !void {
    var session = try loadCliProject(allocator, io, project_path);
    defer session.deinit();

    const bounce_range = ws.bounce.range(&session, 2.0);
    ws.bounce.writeFile(allocator, io, output_path, &session, bounce_range, .pcm16) catch |err| {
        if (err == error.RefusingToOverwriteProject) return refusedProjectOverwrite(io, output_path);
        return err;
    };

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    try stdout_writer.interface.print("rendered {d:.2}s ({d} frames) at {d} Hz -> {s}\n", .{
        ws.types.framesToSeconds(bounce_range.total_frames, session.project.sample_rate),
        bounce_range.total_frames,
        session.project.sample_rate,
        output_path,
    });
    try stdout_writer.interface.flush();
}

fn refusedProjectOverwrite(io: std.Io, path: []const u8) !void {
    var stderr_buffer: [512]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    try stderr_writer.interface.print("wstudio: refusing to overwrite project file '{s}' with audio\n", .{path});
    try stderr_writer.interface.flush();
    return error.CliReported;
}

fn renderProjectStems(allocator: std.mem.Allocator, io: std.Io, project_path: []const u8, output_dir: []const u8) !void {
    var session = try loadCliProject(allocator, io, project_path);
    defer session.deinit();
    try std.Io.Dir.cwd().createDirPath(io, output_dir);

    const bounce_range = ws.bounce.range(&session, 2.0);

    var name_buffer: [64]u8 = undefined;
    var path_buffer: [4096]u8 = undefined;
    var rendered: usize = 0;
    for (0..session.project.tracks.items.len) |i| {
        if (std.meta.activeTag(session.racks.items[i].instrument) == .empty) continue;
        ws.bounce.soloStem(&session, i);

        const name = ws.bounce.stemName(&name_buffer, session.project.tracks.items[i].name, i);
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}.wav", .{ output_dir, name });
        ws.bounce.writeFile(allocator, io, path, &session, bounce_range, .pcm16) catch |err| {
            if (err == error.RefusingToOverwriteProject) return refusedProjectOverwrite(io, path);
            return err;
        };
        rendered += 1;
    }

    var stdout_buffer: [256]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    try stdout_writer.interface.print("rendered {d} stem(s) -> {s}/\n", .{ rendered, output_dir });
    try stdout_writer.interface.flush();
}

const out_path = "out.wav";
/// Played on the a-row piano layout in insert mode (octave 4).
const melody = "asdfds";
const note_seconds = 0.25; // eighth notes at 120 bpm
const tail_seconds = 2.0;

fn renderDemo(allocator: std.mem.Allocator, io: std.Io) !void {
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    // --- project + engine -----------------------------------------------
    var project = ws.Project.init(allocator);
    defer project.deinit();
    _ = try project.addTrack(.{ .name = "lead", .gain_db = -3.0 });
    const sr = project.sample_rate;

    var engine = try ws.Engine.init(allocator, sr);
    defer engine.deinit();
    engine.loadProject(&project);

    // --- device chain: synth -> compressor -> delay -> reverb ------------
    var synth = try ws.dsp.PolySynth.init(allocator, sr);
    defer synth.deinit();
    var comp = ws.dsp.Compressor.init(sr);
    var delay = try ws.dsp.StereoDelay.init(allocator, sr, 2.0);
    defer delay.deinit(allocator);
    delay.time_s = 0.375; // dotted eighth at 120 bpm
    var reverb = try ws.dsp.Reverb.init(allocator, sr);
    defer reverb.deinit(allocator);

    engine.setTrackChain(0, &.{
        synth.device(),
        comp.device(),
        delay.device(),
        reverb.device(),
    });

    // --- melody: keystrokes -> modal input -> engine commands ------------
    const Timed = struct { frame: u64, cmd: ws.engine.Command };
    var score: std.ArrayList(Timed) = .empty;
    defer score.deinit(allocator);

    try score.append(allocator, .{ .frame = 0, .cmd = .play });
    var modal: ws.ModalInput = .{};
    _ = modal.handle(.{ .char = 'i' }); // enter insert mode: keys are notes now
    const note_frames = ws.types.secondsToFrames(note_seconds, sr);
    for (melody, 0..) |key, i| {
        const action = modal.handle(.{ .char = key });
        if (action != .note) continue;
        const pitch = action.note.pitch;
        const start = note_frames * i;
        try score.append(allocator, .{ .frame = start, .cmd = .{
            .note_on = .{ .track = 0, .note = pitch, .velocity = 0.9 },
        } });
        try score.append(allocator, .{ .frame = start + note_frames * 4 / 5, .cmd = .{
            .note_off = .{ .track = 0, .note = pitch },
        } });
    }

    // --- offline render ---------------------------------------------------
    const total_frames = note_frames * melody.len + ws.types.secondsToFrames(tail_seconds, sr);
    const buffer = try allocator.alloc(ws.types.Sample, total_frames * ws.engine.channels);
    defer allocator.free(buffer);

    const block_samples = ws.types.default_block_frames * ws.engine.channels;
    var next_event: usize = 0;
    var offset: usize = 0;
    while (offset < buffer.len) {
        const frame_pos = offset / ws.engine.channels;
        while (next_event < score.items.len and score.items[next_event].frame <= frame_pos) {
            _ = engine.send(score.items[next_event].cmd);
            next_event += 1;
        }
        const end = @min(offset + block_samples, buffer.len);
        engine.process(buffer[offset..end]);
        offset = end;
    }

    // --- bounce to disk ----------------------------------------------------
    writeDemoWav(io, out_path, buffer, sr) catch |err| {
        if (err == error.RefusingToOverwriteProject) return refusedProjectOverwrite(io, out_path);
        return err;
    };

    try stdout.print(
        "played \"{s}\" through synth -> comp -> delay -> reverb\n" ++
            "rendered {d:.2}s ({d} frames) at {d} Hz -> {s}\n" ++
            "transport: {d:.2} beats @ {d:.0} bpm\n",
        .{
            melody,
            ws.types.framesToSeconds(total_frames, sr),
            total_frames,
            sr,
            out_path,
            engine.transport.positionBeats(),
            engine.transport.tempo_bpm,
        },
    );
    try stdout.flush();
}

fn writeDemoWav(io: std.Io, path: []const u8, samples: []const ws.types.Sample, sample_rate: u32) !void {
    if (try ws.persist.isProjectFile(io, path)) return error.RefusingToOverwriteProject;
    var output = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer output.deinit(io);
    var file_buffer: [4096]u8 = undefined;
    var writer = output.file.writer(io, &file_buffer);
    try ws.wav.write(&writer.interface, sample_rate, ws.engine.channels, samples, .pcm16);
    try writer.interface.flush();
    try output.file.sync(io);
    try output.replace(io);
}

test "export refuses to replace a mix if a sandboxed plugin dies" {
    const testing = std.testing;
    if (builtin.os.tag != .linux or !ws.plugin_host.bridge.sandboxActive()) return error.SkipZigTest;
    const plugin_path = std.c.getenv("WSTUDIO_TEST_CLAP") orelse return error.SkipZigTest;
    var session = try ws.Session.initDefault(testing.allocator);
    defer session.deinit();
    try session.setClapInstrument(0, std.mem.span(plugin_path), "studio.wstudio.test.instrument");
    const bridge = session.racks.items[0].instrument.clap.impl.bridged;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/mix.wav", .{&tmp.sub_path});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "mix.wav", .data = "previous mix" });
    const selection: ws.bounce.Range = .{ .start_frame = 0, .total_frames = 1024, .content_frames = 1024, .has_loop_region = false };
    {
        const job = try ws.bounce.WavRender.create(testing.allocator, testing.io, path, &session, selection, .pcm16);
        defer job.destroy();
        try testing.expect(try job.step());
        try std.posix.kill(bridge.child.id.?, .KILL);
        const deadline = ws.plugin_host.transport.monotonicNs() + 2 * std.time.ns_per_s;
        while (!bridge.isDead() and ws.plugin_host.transport.monotonicNs() < deadline)
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        try testing.expect(bridge.isDead());
        try testing.expectError(error.PluginCrashed, job.step());
    }
    try testing.expectError(error.PluginCrashed, ws.bounce.writeFile(testing.allocator, testing.io, path, &session, selection, .pcm16));
    try testing.expectEqualStrings("previous mix", try tmp.dir.readFile(testing.io, "mix.wav", &buf));
}

test "demo render leaves an existing .tmp sibling intact" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/demo.wav", .{&tmp.sub_path});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "demo.wav.tmp", .data = "another writer" });
    try writeDemoWav(std.testing.io, path, &.{ 0.1, 0.2 }, 48_000);
    try std.testing.expectEqualStrings("another writer", try tmp.dir.readFile(std.testing.io, "demo.wav.tmp", &buf));
}

test "demo render refuses to overwrite a project" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/out.wav", .{&tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = &ws.persist.bundle_magic });

    try std.testing.expectError(error.RefusingToOverwriteProject, writeDemoWav(std.testing.io, path, &.{}, 48_000));
    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(ws.persist.bundle_magic.len + 1));
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualSlices(u8, &ws.persist.bundle_magic, data);

    const existing_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/existing.wav", .{&tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = existing_path, .data = "existing" });
    var io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.fileSync = diskQuotaOnSync;
    io.vtable = &vtable;
    try std.testing.expectError(error.DiskQuota, writeDemoWav(io, existing_path, &.{}, 48_000));
    const existing = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, existing_path, std.testing.allocator, .limited(9));
    defer std.testing.allocator.free(existing);
    try std.testing.expectEqualStrings("existing", existing);
}

test {
    _ = config_mod;
    _ = @import("ui/app.zig");
    _ = @import("tui/tui.zig");
    _ = @import("tui/input_decode.zig");
    _ = @import("tui/theme.zig");
    if (builtin.os.tag == .windows) {
        _ = @import("tui/terminal_windows.zig");
    } else {
        _ = @import("tui/terminal.zig");
    }
    _ = @import("ui/icons.zig");
    // The GUI is only imported inside `startFrontend`'s switch arm, which a
    // test build never analyses - so every test under src/gui/ was silently
    // collected by nothing and `zig build test` reported them as passing by
    // never running them. Naming the module here is what puts them in the
    // test binary; the guard matches `startFrontend`'s own.
    if (build_options.gui) _ = @import("gui/gui.zig");
}

test "frontend links against the engine library" {
    // Heap-allocated, not by value: Engine is over 1 MiB, and a by-value
    // local blows macOS's default thread stack - see
    // [[reference_wstudio_gotchas]].
    const engine = try std.testing.allocator.create(ws.Engine);
    defer std.testing.allocator.destroy(engine);
    engine.* = try ws.Engine.init(std.testing.allocator, ws.types.default_sample_rate);
    defer engine.deinit();
    _ = engine.send(.play);
    var block: [64]ws.types.Sample = undefined;
    engine.process(&block);
    try std.testing.expect(engine.transport.playing);
}

test "project paths are not truncated" {
    const path = "nested/" ++ ("a" ** 512) ++ "/song.wsj";
    const owned = try dupeInitPath(std.testing.allocator, path);
    defer std.testing.allocator.free(owned);

    try std.testing.expectEqualStrings(path, owned);
}

test "CLI argument counts reject extras" {
    try std.testing.expect(validArgCount("devices", 1));
    try std.testing.expect(!validArgCount("devices", 2));
    try std.testing.expect(validArgCount("--gui", 2));
    try std.testing.expect(!validArgCount("--gui", 3));
    try std.testing.expect(!validArgCount("song.wsj", 2));
}
