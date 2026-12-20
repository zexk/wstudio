//! Exercises the two failure modes out-of-process sandboxing exists for:
//! a plugin process that crashes, and one that stops responding without
//! exiting. Drives `Bridge` directly (not through `ClapPlugin`) so the
//! child can be killed/stopped from outside without needing a
//! deliberately-misbehaving plugin fixture - a real SIGKILL/SIGSTOP is a
//! more faithful stand-in for "third-party plugin misbehaves" than a
//! cooperative one anyway.

const std = @import("std");
const ws = @import("wstudio");
const bridge_mod = ws.plugin_host.bridge;
const transport = ws.plugin_host.transport;

/// Generous bound for "the bridge noticed and stopped waiting" - well
/// above `Bridge`'s internal 40ms per-block deadline and reaper latency,
/// well below "this looks like a hang" from a human running the suite.
const assert_bound_ns: u64 = 2 * std.time.ns_per_s;

fn expectWithin(deadline_ns: u64, predicate: anytype) !void {
    if (!transport.waitUntil(deadline_ns, predicate)) return error.TimedOutWaitingForCondition;
}

pub fn main(init: std.process.Init) !void {
    // The whole sandboxing feature is Linux-only for now (see
    // bridge.zig's doc comment) - `Bridge.spawn` itself would just
    // return `error.SandboxUnsupportedOnThisPlatform` here, so skip
    // outright rather than fail CI on the platforms that don't build the
    // bridge child at all yet.
    if (@import("builtin").os.tag != .linux) return;

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.skip();
    const plugin_path = args.next() orelse return error.MissingPluginPath;

    try testCrash(init.gpa, plugin_path);
    try testHang(init.gpa, plugin_path);
    try testLoadFailure(init.gpa);
    try testSpawnTimeout(init.gpa, plugin_path);
}

/// A fast plugin can finish its handshake before the watchdog even starts.
/// Delay startup so only the watchdog closing the pipe can unblock the read
/// within the bound. A normal plugin load failure must not pass this test.
fn testSpawnTimeout(gpa: std.mem.Allocator, plugin_path: []const u8) !void {
    const saved_timeout = bridge_mod.spawn_timeout_ns;
    bridge_mod.spawn_timeout_ns = 0;
    defer bridge_mod.spawn_timeout_ns = saved_timeout;

    const before = transport.monotonicNs();
    if (bridge_mod.Bridge.spawn(gpa, .{
        .kind = .clap,
        .path = plugin_path,
        .plugin_id = "studio.wstudio.test.slow-load",
        .sample_rate = 48_000,
    })) |bridge| {
        bridge.deinit();
        return error.WatchdogDidNotFire;
    } else |err| {
        try std.testing.expectEqual(error.RpcClosed, err);
    }
    try std.testing.expect(transport.monotonicNs() - before < assert_bound_ns);
}

/// A child that reports it could not load the plugin is an ordinary error,
/// not a crash: `spawn` has to reap that child and return, without tripping
/// `Child.wait`'s `assert(id != null)` on a child it already reaped.
fn testLoadFailure(gpa: std.mem.Allocator) !void {
    try std.testing.expectError(
        error.PluginLoadFailedInChild,
        bridge_mod.Bridge.spawn(gpa, .{ .kind = .clap, .path = "/dev/null", .plugin_id = "", .sample_rate = 48_000 }),
    );
}

fn testCrash(gpa: std.mem.Allocator, plugin_path: []const u8) !void {
    const b = try bridge_mod.Bridge.spawn(gpa, .{ .kind = .clap, .path = plugin_path, .plugin_id = "", .sample_rate = 48_000 });
    defer b.deinit();

    // Sanity: the bridge actually works before we kill it.
    try std.testing.expectEqual(@as(u32, 16), b.latencyFrames());
    var buf = [_]f32{ 1, 1, 1, 1 };
    b.processBlock(&buf, &.{}, null);
    try std.testing.expect(!b.isDead());

    const pid = b.child.id orelse return error.NoChildPid;
    try std.posix.kill(pid, .KILL);

    const DeadPred = struct {
        b: *bridge_mod.Bridge,
        pub fn check(p: @This()) bool {
            return p.b.isDead();
        }
    };
    try expectWithin(transport.monotonicNs() + assert_bound_ns, DeadPred{ .b = b });

    // Post-crash: process() must degrade to silence, never hang or
    // propagate the crash to this (parent) process.
    buf = .{ 1, 1, 1, 1 };
    const before = transport.monotonicNs();
    b.processBlock(&buf, &.{}, null);
    const elapsed = transport.monotonicNs() - before;
    try std.testing.expect(elapsed < assert_bound_ns);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0, 0, 0 }, &buf);
    try std.testing.expect(b.takeCrashed());
    try std.testing.expect(!b.takeCrashed());
    try std.testing.expectEqual(@as(u32, 0), b.latencyFrames());

    // `deinit()` on an already-dead bridge must not hang or hit the
    // kill-on-an-already-reaped-pid panic this test would otherwise catch
    // (see bridge.zig's `deinit` doc comment for the incident this guards).
}

fn testHang(gpa: std.mem.Allocator, plugin_path: []const u8) !void {
    const b = try bridge_mod.Bridge.spawn(gpa, .{ .kind = .clap, .path = plugin_path, .plugin_id = "", .sample_rate = 48_000 });
    defer b.deinit();

    // A control round trip would return the fixture's 16 instead of the
    // snapshot. Check this before SIGSTOP so a regression cannot hang CI.
    @atomicStore(u32, &b.block.latency_frames, 32, .release);
    try std.testing.expectEqual(@as(u32, 32), b.latencyFrames());
    _ = b.serviceMainThread();
    try std.testing.expectEqual(@as(u32, 16), b.latencyFrames());

    var buf = [_]f32{ 1, 1, 1, 1 };
    b.processBlock(&buf, &.{}, null);
    try std.testing.expect(!b.isDead());

    const pid = b.child.id orelse return error.NoChildPid;
    try std.posix.kill(pid, .STOP); // stuck, not exited - the reaper's wait() won't fire
    var status: u32 = 0;
    if (std.os.linux.waitpid(pid, &status, std.os.linux.W.UNTRACED) != @as(usize, @intCast(pid)) or
        !std.os.linux.W.IFSTOPPED(status)) return error.ChildDidNotStop;

    buf = .{ 1, 1, 1, 1 };
    const before = transport.monotonicNs();
    const cpu = std.Io.Clock.cpu_thread.now(b.io_threaded.io());
    b.processBlock(&buf, &.{}, null);
    const spent = cpu.durationTo(std.Io.Clock.cpu_thread.now(b.io_threaded.io()));
    const elapsed = transport.monotonicNs() - before;
    // The callback must sleep for the stalled worker's timeout. A realtime
    // spin or sched_yield can keep a worker on the same core from running.
    try std.testing.expect(spent.nanoseconds < 10 * std.time.ns_per_ms);
    try std.testing.expect(elapsed < assert_bound_ns);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0, 0, 0 }, &buf);
    try std.testing.expectEqual(@as(u32, 1), b.takeStalledBlocks());
    try std.testing.expectEqual(@as(u32, 0), b.takeStalledBlocks());

    // The late worker still owns the input until it finishes that block.
    const pending = b.last_input_seq;
    buf = .{ 2, 2, 2, 2 };
    b.processBlock(&buf, &.{}, null);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0, 0, 0 }, &buf);
    try std.testing.expectEqual(pending, @atomicLoad(u64, &b.block.input_seq, .acquire));
    try std.testing.expectEqual(@as(f32, 1), b.block.audio_in[0][0]);
    try std.testing.expectEqual(@as(u32, 1), b.takeStalledBlocks());

    try std.posix.kill(pid, .CONT);
    try std.testing.expect(b.block.waitForOutput(pending, transport.monotonicNs() + assert_bound_ns));
    buf = .{ -1, 1, -1, 1 };
    b.processBlock(&buf, &.{}, null);
    try std.testing.expect(buf[0] < 0 and buf[1] > 0);
    try std.testing.expectEqual(@as(u32, 0), b.takeStalledBlocks());
}
