const std = @import("std");
const linux = std.os.linux;
const Input = @import("pad_instrument.zig").Input;
const Key = @import("pad_instrument.zig").Key;
const App = @import("../ui/app.zig").App;

fd: i32 = -1,
input: Input = .{},
left_x: f32 = 0,
left_y: f32 = 0,
right_x: f32 = 0,
right_y: f32 = 0,
trigger_axes: u32 = 0,
retry_ns: i96 = 0,
axes: [64]u8 = undefined,
buttons: [512]u16 = undefined,

const Pad = @This();
const Event = extern struct { time: u32, value: i16, kind: u8, number: u8 };

pub fn close(self: *Pad) void {
    if (@import("builtin").os.tag != .linux) return;
    if (self.fd >= 0) _ = linux.close(self.fd);
    self.fd = -1;
    self.input = .{};
    self.left_x = 0;
    self.left_y = 0;
    self.right_x = 0;
    self.right_y = 0;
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

fn dispatch(self: *Pad, app: *App) void {
    var input = self.input;
    input.keys |= self.trigger_axes;
    app.pad_instrument.update(app, input, true);
}

pub fn poll(self: *Pad, app: *App) void {
    if (@import("builtin").os.tag != .linux) return;
    defer self.dispatch(app);
    if (self.fd < 0) {
        if (app.now_ns < self.retry_ns or (app.view != .piano_roll and app.view != .tracks and app.view != .drum_grid and app.view != .slicer_grid)) return;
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
                    0x136 => .l1,
                    0x137 => .r1,
                    0x138 => .l2,
                    0x139 => .r2,
                    0x13a => .select,
                    0x13b => .start,
                    0x13c => .guide,
                    0x13d => .l3,
                    0x13e => .r3,
                    0x220 => .up,
                    0x221 => .down,
                    0x222 => .left,
                    0x223 => .right,
                    else => continue,
                };
                set(&self.input.keys, key, ev.value != 0);
            },
            2 => {
                if (ev.number >= self.axes.len) continue;
                const value = @as(f32, @floatFromInt(ev.value)) / 32767.0;
                switch (self.axes[ev.number]) {
                    0 => self.left_x = value,
                    1 => self.left_y = value,
                    3 => self.right_x = value,
                    4 => self.right_y = value,
                    16 => {
                        set(&self.input.keys, .left, ev.value < 0);
                        set(&self.input.keys, .right, ev.value > 0);
                    },
                    17 => {
                        set(&self.input.keys, .up, ev.value < 0);
                        set(&self.input.keys, .down, ev.value > 0);
                    },
                    2 => set(&self.trigger_axes, .l2, ev.value > 0),
                    5 => set(&self.trigger_axes, .r2, ev.value > 0),
                    else => continue,
                }
                self.input.sticks(self.left_x, self.left_y, self.right_x, self.right_y);
            },
            else => continue,
        }
        self.dispatch(app);
    }
}

fn set(mask: *u32, key: Key, pressed: bool) void {
    if (pressed) mask.* |= key.bit() else mask.* &= ~key.bit();
}
