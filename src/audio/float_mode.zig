//! Filter and reverb tails can spend seconds in the subnormal range.
//! Keep that arithmetic off the slow path for one render, including when
//! an offline bounce borrows the UI thread.

const std = @import("std");
const arch = @import("builtin").cpu.arch;
const FloatMode = @This();
const Register = if (arch == .x86_64) u32 else u64;
const flush: Register = switch (arch) {
    .x86_64 => (1 << 15) | (1 << 6), // MXCSR: flush results and zero denormal inputs
    .aarch64, .aarch64_be => 1 << 24, // FPCR.FZ
    else => 0,
};
pub const supported = flush != 0;

saved: Register,

pub fn enter() FloatMode {
    const saved = read();
    write(saved | flush);
    return .{ .saved = saved };
}

pub fn restore(self: FloatMode) void {
    write(self.saved);
}

fn read() Register {
    switch (arch) {
        .x86_64 => {
            var value: u32 = undefined;
            asm volatile ("stmxcsr (%%rax)"
                :
                : [reg] "{rax}" (&value),
                : .{ .memory = true });
            return value;
        },
        .aarch64, .aarch64_be => return asm volatile ("mrs %[value], fpcr"
            : [value] "=r" (-> u64),
        ),
        else => return 0,
    }
}

fn write(value: Register) void {
    switch (arch) {
        .x86_64 => asm volatile ("ldmxcsr (%%rax)"
            :
            : [reg] "{rax}" (&value),
            : .{ .memory = true, .mxcsr = true }),
        .aarch64, .aarch64_be => asm volatile ("msr fpcr, %[value]"
            :
            : [value] "r" (value),
            : .{ .memory = true, .fpcr = true }),
        else => {},
    }
}

test "audio float mode preserves the caller's controls across nested renders" {
    const original = read();
    defer write(original);
    const normal = original & ~flush;
    write(normal);
    {
        const outer = enter();
        defer outer.restore();
        try std.testing.expectEqual(normal | flush, read());
        const inner = enter();
        inner.restore();
        try std.testing.expectEqual(normal | flush, read());
    }
    try std.testing.expectEqual(normal, read());
}
