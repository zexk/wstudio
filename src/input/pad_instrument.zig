const std = @import("std");
const ws = @import("wstudio");
const App = @import("../ui/app.zig").App;

pub const Key = enum(u5) {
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
    l1,
    r1,
    start,
    guide,
    l3,
    r3,

    pub fn bit(self: Key) u32 {
        return @as(u32, 1) << @intFromEnum(self);
    }
};

pub const Input = struct {
    keys: u32 = 0,
    bend: i16 = 0,
    wheel: u7 = 0,
    /// Left stick pushed up (positive) or pulled down (negative), -1 to 1.
    lift: f32 = 0,

    fn travel(value: f32) f32 {
        // Ignore stick drift, then use the full MIDI range past the dead zone.
        return std.math.clamp((value - 0.10) / 0.90, 0, 1);
    }

    /// Axes as both GLFW and the Linux joystick API report them: y grows
    /// downward.
    pub fn sticks(self: *Input, left_x: f32, left_y: f32, right_x: f32, right_y: f32) void {
        self.bend = @intFromFloat(@round(travel(@abs(left_x)) * @as(f32, if (left_x < 0) -8192 else 8191)));
        self.wheel = @intFromFloat(@round(travel(@sqrt(right_x * right_x + right_y * right_y)) * 127));
        self.lift = if (left_y < 0) travel(-left_y) else -travel(left_y);
    }

    /// Buttons carry no velocity, so the resting stick plays the configured
    /// default and the left stick's travel shades it: down toward a tenth of
    /// it, up toward full force (after Ariza, NIME 2012).
    pub fn velocity(self: Input, default: f32) f32 {
        return if (self.lift >= 0) default + (1 - default) * self.lift else default * (1 + 0.9 * self.lift);
    }

    /// Pushing up past rest also swells what is already held.
    pub fn pressure(self: Input) u7 {
        return @intFromFloat(@round(@max(self.lift, 0) * 127));
    }
};

const Pad = @This();
melody: bool = false,
bend: i16 = 0,
wheel: u7 = 0,
pressure: u7 = 0,
repeat: ws.dsp.device.NoteRepeat = .{},
previous: u32 = 0,
blocked: u32 = 0,
track: ?u16 = null,
sounding: u128 = 0,

fn target(app: *App) ?u16 {
    if (app.modal.mode != .normal and app.modal.mode != .insert) return null;
    const track = switch (app.view) {
        .tracks => app.cursorTrack() orelse return null,
        .piano_roll => app.piano_track,
        .drum_grid => app.drum_track,
        .slicer_grid => app.slicer_track,
        else => return null,
    };
    if (track >= app.session.racks.items.len) return null;
    return switch (app.session.racks.items[track].instrument) {
        .poly_synth, .sampler, .soundfont, .acoustic, .clap, .vst3, .drum_machine, .slicer => track,
        else => null,
    };
}

fn chordQuality(keys: u32) ws.theory.ChordQuality {
    const extended = keys & Key.r2.bit() != 0;
    return switch (keys & (Key.l1.bit() | Key.r1.bit())) {
        0 => if (extended) .seventh else .triad,
        Key.l1.bit() => if (extended) .sus4 else .sus2,
        Key.r1.bit() => if (extended) .ninth else .add9,
        else => if (extended) .thirteenth else .eleventh,
    };
}

/// A drum or slicer track takes the note number as a pad or slice index.
/// The eight buttons play eight pads; L1 and R1 page through four banks.
fn pads(keys: u32) u128 {
    const bank: u7 = @as(u7, @intFromBool(keys & Key.l1.bit() != 0)) + 2 * @as(u7, @intFromBool(keys & Key.r1.bit() != 0));
    return @as(u128, keys & 0xff) << 8 * bank;
}

fn pitches(self: Pad, keys: u32, scale: ws.theory.Scale, octave: u4) u128 {
    if (keys & 0xff == 0) return 0;
    const intervals = scale.kind.intervals();
    const lower = keys & Key.l2.bit() != 0;
    const upper = keys & Key.r2.bit() != 0;
    const shift: i32 = if (self.melody) 12 * (@as(i32, @intFromBool(upper)) - @as(i32, @intFromBool(lower))) else 0;
    const accidental: i32 = if (self.melody) @as(i32, @intFromBool(keys & Key.r1.bit() != 0)) - @as(i32, @intFromBool(keys & Key.l1.bit() != 0)) else 0;
    const base = (@as(i32, octave) + 1) * 12 + scale.root + shift + accidental;
    var notes: u128 = 0;
    for (0..8) |degree| {
        if (keys & (@as(u32, 1) << @intCast(degree)) == 0) continue;
        const pitch = base + intervals[degree % intervals.len] + @as(i32, @intCast(degree / intervals.len)) * 12;
        if (pitch < 0 or pitch > 127) continue;
        if (self.melody) {
            notes |= @as(u128, 1) << @intCast(pitch);
        } else {
            const chord = scale.chordAt(@intCast(pitch), chordQuality(keys)).inverted(@intFromBool(lower));
            for (chord.pitches[0..chord.count]) |note| notes |= @as(u128, 1) << note;
        }
    }
    return notes;
}

fn expression(self: *Pad, app: *App, track: u16, bend: i16, wheel: u7, pressure: u7) bool {
    if (bend != self.bend) {
        if (!app.session.engine.send(.{ .pitch_bend = .{ .track = track, .bend = bend } })) return false;
        self.bend = bend;
    }
    if (wheel != self.wheel) {
        if (!app.session.engine.send(.{ .cc = .{ .track = track, .cc = 1, .value = wheel } })) return false;
        self.wheel = wheel;
    }
    if (pressure != self.pressure) {
        if (!app.session.engine.send(.{ .channel_pressure = .{ .track = track, .value = @as(f32, @floatFromInt(pressure)) / 127 } })) return false;
        self.pressure = pressure;
    }
    return true;
}

fn noteRepeat(self: *Pad, app: *App, track: u16, repeat: ws.dsp.device.NoteRepeat) bool {
    if (std.meta.eql(repeat, self.repeat)) return true;
    if (!app.session.engine.send(.{ .note_repeat = .{ .track = track, .repeat = repeat } })) return false;
    self.repeat = repeat;
    return true;
}

pub fn update(self: *Pad, app: *App, input: Input, focused: bool) void {
    const keys = input.keys;
    const next = if (focused) target(app) else null;
    if (next != self.track) self.blocked |= self.previous;
    self.blocked &= keys;
    if (next == null) self.blocked |= keys;
    if (next != null and keys & ~self.previous & Key.select.bit() != 0) {
        self.melody = !self.melody;
        app.setStatus("gamepad {s}", .{if (self.melody) "melody" else "chords"});
    }
    const pressed = keys & ~self.previous & ~self.blocked;
    if (next != null) {
        if (pressed & Key.start.bit() != 0) app.applyAction(.toggle_play, app.now_ns);
        if (pressed & Key.l3.bit() != 0) app.modal.octave -|= 1;
        if (pressed & Key.r3.bit() != 0) app.modal.octave = @min(8, app.modal.octave +| 1);
        if (keys & Key.guide.bit() != 0) self.blocked |= keys & 0xff;
    }
    self.previous = keys;
    const scale = app.session.project.scale orelse ws.theory.Scale{};
    const grid = if (next) |track| switch (app.session.racks.items[track].instrument) {
        .drum_machine, .slicer => true,
        else => false,
    } else false;
    const wanted = if (next == null) 0 else if (grid) pads(keys & ~self.blocked) else self.pitches(keys & ~self.blocked, scale, app.modal.octave);
    var release = if (self.track == next) self.sounding & ~wanted else self.sounding;
    while (release != 0) : (release &= release - 1) {
        const pitch: u7 = @intCast(@ctz(release));
        if (!app.session.engine.send(.{ .note_off = .{ .track = self.track.?, .note = pitch } })) return;
        self.sounding &= ~(@as(u128, 1) << pitch);
    }
    if (self.track != next) {
        if (self.track) |old| {
            if (!self.expression(app, old, 0, 0, 0)) return;
            if (!self.noteRepeat(app, old, .{})) return;
        }
    }
    self.track = next;
    if (next) |track| if (!self.expression(app, track, input.bend, input.wheel, input.pressure())) return;
    const velocity = input.velocity(app.default_velocity);
    if (next) |track| {
        // R2 has no chord role on a step grid, so there it holds the pads in
        // note repeat, and the right stick thins the stream out (after
        // Ariza's pulse-stream gates, NIME 2012).
        const repeat: ws.dsp.device.NoteRepeat = if (grid and keys & ~self.blocked & Key.r2.bit() != 0 and wanted != 0) .{
            .mask = @truncate(wanted),
            .velocity = @intFromFloat(@round(velocity * 127)),
            .prob = @intCast(100 - @as(u32, input.wheel) * 100 / 127),
        } else .{};
        if (!self.noteRepeat(app, track, repeat)) return;
    }
    var attack = wanted & ~self.sounding;
    while (attack != 0) : (attack &= attack - 1) {
        const pitch: u7 = @intCast(@ctz(attack));
        if (!app.session.engine.send(.{ .note_on = .{ .track = next.?, .note = pitch, .velocity = velocity } })) return;
        self.sounding |= @as(u128, 1) << pitch;
        app.captureInputNote(next.?, pitch, @intFromFloat(@round(velocity * 127)));
    }
}
