const ws = @import("wstudio");
const App = @import("../ui/app.zig").App;

pub const Key = enum(u4) {
    left,
    up,
    right,
    down,
    west,
    north,
    east,
    south,
    l2,
    r2,
    select,

    pub fn bit(self: Key) u16 {
        return @as(u16, 1) << @intFromEnum(self);
    }
};

const Pad = @This();
melody: bool = false,
previous: u16 = 0,
blocked: u16 = 0,
track: ?u16 = null,
sounding: u128 = 0,

fn target(app: *App) ?u16 {
    if (app.modal.mode != .normal and app.modal.mode != .insert) return null;
    const track = switch (app.view) {
        .tracks => app.cursorTrack() orelse return null,
        .piano_roll => app.piano_track,
        else => return null,
    };
    if (track >= app.session.racks.items.len) return null;
    return switch (app.session.racks.items[track].instrument) {
        .poly_synth, .sampler, .soundfont, .acoustic, .clap, .vst3 => track,
        else => null,
    };
}

fn pitches(self: Pad, keys: u16, scale: ws.theory.Scale, octave: u4) u128 {
    if (keys & 0xff == 0) return 0;
    const intervals = scale.kind.intervals();
    const lower = keys & Key.l2.bit() != 0;
    const upper = keys & Key.r2.bit() != 0;
    const shift: i32 = if (self.melody) 12 * (@as(i32, @intFromBool(upper)) - @as(i32, @intFromBool(lower))) else 0;
    const base = (@as(i32, octave) + 1) * 12 + scale.root + shift;
    var notes: u128 = 0;
    for (0..8) |degree| {
        if (keys & (@as(u16, 1) << @intCast(degree)) == 0) continue;
        const pitch = base + intervals[degree % intervals.len] + @as(i32, @intCast(degree / intervals.len)) * 12;
        if (pitch < 0 or pitch > 127) continue;
        if (self.melody) {
            notes |= @as(u128, 1) << @intCast(pitch);
        } else {
            const chord = scale.chordAt(@intCast(pitch), if (upper) .seventh else .triad).inverted(@intFromBool(lower));
            for (chord.pitches[0..chord.count]) |note| notes |= @as(u128, 1) << note;
        }
    }
    return notes;
}

pub fn update(self: *Pad, app: *App, keys: u16, focused: bool) void {
    const next = if (focused) target(app) else null;
    if (next != self.track) self.blocked |= self.previous;
    self.blocked &= keys;
    if (next == null) self.blocked |= keys;
    if (next != null and keys & ~self.previous & Key.select.bit() != 0) {
        self.melody = !self.melody;
        app.setStatus("gamepad {s}", .{if (self.melody) "melody" else "chords"});
    }
    self.previous = keys;
    const scale = app.session.project.scale orelse ws.theory.Scale{};
    const wanted = if (next != null) self.pitches(keys & ~self.blocked, scale, app.modal.octave) else 0;
    var release = if (self.track == next) self.sounding & ~wanted else self.sounding;
    while (release != 0) : (release &= release - 1) {
        const pitch: u7 = @intCast(@ctz(release));
        if (!app.session.engine.send(.{ .note_off = .{ .track = self.track.?, .note = pitch } })) return;
        self.sounding &= ~(@as(u128, 1) << pitch);
    }
    self.track = next;
    var attack = wanted & ~self.sounding;
    while (attack != 0) : (attack &= attack - 1) {
        const pitch: u7 = @intCast(@ctz(attack));
        if (!app.session.engine.send(.{ .note_on = .{ .track = next.?, .note = pitch, .velocity = app.default_velocity } })) return;
        self.sounding |= @as(u128, 1) << pitch;
        app.captureInputNote(next.?, pitch, @intFromFloat(@round(app.default_velocity * 127)));
    }
}
