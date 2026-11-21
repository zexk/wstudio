const std = @import("std");
const linux = std.os.linux;
const Key = @import("pad_instrument.zig").Key;
const App = @import("../ui/app.zig").App;

fd: i32 = -1,
keys: u16 = 0,
trigger_axes: u16 = 0,
retry_ns: i96 = 0,
axes: [64]u8 = undefined,
buttons: [512]u16 = undefined,

const Pad = @This();
const Event = extern struct { time: u32, value: i16, kind: u8, number: u8 };

pub fn close(self: *Pad) void {
    if (@import("builtin").os.tag != .linux) return;
    if (self.fd >= 0) _ = linux.close(self.fd);
    self.fd = -1;
    self.keys = 0;
    self.trigger_axes = 0;
}

fn connect(self: *Pad) void {
    for (0..32) |i| {
        var buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintZ(&buf, "/dev/input/js{d}", .{i}) catch unreachable;
        const result = linux.open(path, .{ .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (linux.errno(result) != .SUCCESS) continue;
        const fd: i32 = @intCast(result);
        var count: u8 = 0;
        if (linux.errno(linux.ioctl(fd, linux.IOCTL.IOR('j', 0x12, u8), @intFromPtr(&count))) == .SUCCESS and
            linux.errno(linux.ioctl(fd, linux.IOCTL.IOR('j', 0x34, [512]u16), @intFromPtr(&self.buttons))) == .SUCCESS and
            std.mem.indexOfScalar(u16, self.buttons[0..count], 0x130) != null and
            linux.errno(linux.ioctl(fd, linux.IOCTL.IOR('j', 0x32, [64]u8), @intFromPtr(&self.axes))) == .SUCCESS)
        {
            self.fd = fd;
            return;
        }
        _ = linux.close(fd);
    }
}

pub fn poll(self: *Pad, app: *App) void {
    if (@import("builtin").os.tag != .linux) return;
    defer app.pad_instrument.update(app, self.keys | self.trigger_axes, true);
    if (self.fd < 0) {
        if (app.now_ns < self.retry_ns or (app.view != .piano_roll and app.view != .tracks)) return;
        self.retry_ns = app.now_ns + std.time.ns_per_s;
        self.connect();
        if (self.fd < 0) return;
    }
    for (0..128) |_| {
        var ev: Event = undefined;
        const n = linux.read(self.fd, std.mem.asBytes(&ev).ptr, @sizeOf(Event));
        if (linux.errno(n) == .AGAIN) return;
        if (n != @sizeOf(Event)) {
            self.close();
            return;
        }
        switch (ev.kind) {
            1 => {
                const key: Key = switch (self.buttons[ev.number]) {
                    0x130 => .south,
                    0x131 => .east,
                    0x134 => .west,
                    0x133 => .north,
                    0x138 => .l2,
                    0x139 => .r2,
                    0x13a => .select,
                    0x220 => .up,
                    0x221 => .down,
                    0x222 => .left,
                    0x223 => .right,
                    else => continue,
                };
                set(&self.keys, key, ev.value != 0);
            },
            2 => {
                if (ev.number >= self.axes.len) continue;
                switch (self.axes[ev.number]) {
                    16 => {
                        set(&self.keys, .left, ev.value < 0);
                        set(&self.keys, .right, ev.value > 0);
                    },
                    17 => {
                        set(&self.keys, .up, ev.value < 0);
                        set(&self.keys, .down, ev.value > 0);
                    },
                    2 => set(&self.trigger_axes, .l2, ev.value > 0),
                    5 => set(&self.trigger_axes, .r2, ev.value > 0),
                    else => continue,
                }
            },
            else => continue,
        }
        app.pad_instrument.update(app, self.keys | self.trigger_axes, true);
    }
}

fn set(mask: *u16, key: Key, pressed: bool) void {
    if (pressed) mask.* |= key.bit() else mask.* &= ~key.bit();
}
