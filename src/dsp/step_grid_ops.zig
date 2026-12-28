//! Step-grid editing shared by `DrumMachine` (pads) and `Slicer` (slices).
//! Both store the identical `[64][]?MidiNote` grid and had a
//! character-for-character copy of these ~20 accessors, differing only in
//! the lane's name. The bodies live here once; each type keeps its own
//! one-line methods so the 200-odd call sites (and their pad/slice
//! vocabulary) are untouched.
//!
//! Grid editing and step *scheduling* are shared (the two types carry the
//! same `song_mode`/`swing`/`next_step_k`/`song_clips` state under the same
//! names, so `scanBlock` takes them as `anytype`). Voice allocation and
//! render genuinely diverge between a drum pad and a slice and stay in
//! their own files.
//!
//! `midi` is `[]const []?MidiNote` throughout: the outer array is never
//! reshaped here, only the notes inside it, so the same parameter serves
//! the readers and the writers.

const std = @import("std");

const DrumMachine = @import("drum_sampler.zig").DrumMachine;
const MidiNote = DrumMachine.MidiNote;
const Cond = DrumMachine.Cond;
const vel_full = DrumMachine.vel_full;

/// Named preset bands `cycleStepVel`'s quick single-key gesture steps
/// through: 127→95→63→31→127.
const vel_presets = [_]u8{ 127, 95, 63, 31 };

/// Preset chances `cycleStepProb` walks, in the order one key press steps
/// through them - the same "a few useful values beat a continuous range you
/// have to nudge" call `vel_presets` already made.
const prob_presets = [_]u8{ 100, 75, 50, 25, 10 };

/// Roll sizes `cycleStepRetrig` walks: off, then the divisions that stay
/// musical inside one step. 0 renders as a plain single hit.
const retrig_presets = [_]u8{ 0, 2, 3, 4, 6, 8 };

/// The note at `lane`/`step`, or null when either is out of range. Every
/// accessor below routes its bounds check through this.
fn at(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16) ?*MidiNote {
    if (lane >= midi.len or step >= step_count) return null;
    return if (midi[lane][step]) |*note| note else null;
}

pub fn stepActive(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16) bool {
    return at(midi, step_count, lane, step) != null;
}

/// Toggle a step on (at full velocity) or off. Out of range does nothing.
pub fn toggleStep(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16) void {
    if (lane >= midi.len or step >= step_count) return;
    midi[lane][step] = if (midi[lane][step] == null)
        DrumMachine.gridNote(lane, step, vel_full)
    else
        null;
}

/// One step's velocity, 0-127 (127 = full, see velGain). 127 for a step
/// with no note, matching a fresh/toggled-on step's default.
pub fn stepVel(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16) u8 {
    const note = at(midi, step_count, lane, step) orelse return vel_full;
    return note.velocity;
}

pub fn setStepVel(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16, level: u8) void {
    if (at(midi, step_count, lane, step)) |note| note.velocity = @intCast(@min(level, vel_full));
}

/// Cycle through the named preset bands (127→95→63→31→127) - a quick
/// single-key gesture; `nudgeStepVel` covers the full 1-127 range.
pub fn cycleStepVel(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16) void {
    const cur = stepVel(midi, step_count, lane, step);
    var idx: usize = vel_presets.len - 1; // not a preset value -> next lands on preset[0]
    for (vel_presets, 0..) |v, i| {
        // zig fmt: off
        if (v == cur) { idx = i; break; }
        // zig fmt: on
    }
    setStepVel(midi, step_count, lane, step, vel_presets[(idx + 1) % vel_presets.len]);
}

/// Nudge one step's velocity by `delta`, clamped to 1..127 - 0 would be
/// silent; the caller's remove-step key covers zeroing a hit.
pub fn nudgeStepVel(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16, delta: i32) void {
    const cur: i32 = stepVel(midi, step_count, lane, step);
    setStepVel(midi, step_count, lane, step, @intCast(std.math.clamp(cur + delta, 1, 127)));
}

/// Fire chance of the step in percent; 100 on an empty step.
pub fn stepProb(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16) u8 {
    const note = at(midi, step_count, lane, step) orelse return 100;
    return note.prob;
}

/// Set the chance outright, clamped to 0-100. The keyboard only walks
/// `prob_presets`; scripts (and anything else wanting an exact value) need
/// the direct setter, same split `stepVel` already has.
pub fn setStepProb(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16, percent: i32) void {
    if (at(midi, step_count, lane, step)) |note| note.prob = @intCast(std.math.clamp(percent, 0, 100));
}

pub fn cycleStepProb(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16) void {
    const note = at(midi, step_count, lane, step) orelse return;
    for (prob_presets, 0..) |p, i| {
        if (note.prob == p) {
            note.prob = prob_presets[(i + 1) % prob_presets.len];
            return;
        }
    }
    note.prob = prob_presets[0];
}

/// Timing offset of the step as a percent of one step; 0 on an empty one.
pub fn stepMicro(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16) i8 {
    const note = at(midi, step_count, lane, step) orelse return 0;
    return note.micro;
}

/// Half a step either way. Past that a hit would cross its neighbour's
/// boundary, which is a different step, not a feel.
pub fn setStepMicro(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16, pct: i32) void {
    if (at(midi, step_count, lane, step)) |note| note.micro = @intCast(std.math.clamp(pct, -50, 50));
}

pub fn nudgeStepMicro(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16, delta: i32) void {
    setStepMicro(midi, step_count, lane, step, @as(i32, stepMicro(midi, step_count, lane, step)) + delta);
}

/// Hits packed into the step; 0 (a plain single hit) on an empty step.
pub fn stepRetrig(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16) u8 {
    const note = at(midi, step_count, lane, step) orelse return 0;
    return note.retrig;
}

/// Set the roll size outright, clamped to 0-8 (the widest `retrig_presets`
/// entry). Direct-setter twin of `cycleStepRetrig`.
pub fn setStepRetrig(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16, hits: i32) void {
    if (at(midi, step_count, lane, step)) |note| note.retrig = @intCast(std.math.clamp(hits, 0, 8));
}

pub fn cycleStepRetrig(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16) void {
    const note = at(midi, step_count, lane, step) orelse return;
    for (retrig_presets, 0..) |r, i| {
        if (note.retrig == r) {
            note.retrig = retrig_presets[(i + 1) % retrig_presets.len];
            return;
        }
    }
    note.retrig = retrig_presets[0];
}

/// Trig condition on the step; `always` on an empty step.
pub fn stepCond(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16) Cond {
    const note = at(midi, step_count, lane, step) orelse return .always;
    return note.cond;
}

/// Set the condition outright. Direct-setter twin of `cycleStepCond`.
pub fn setStepCond(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16, cond: Cond) void {
    if (at(midi, step_count, lane, step)) |note| note.cond = cond;
}

/// Walk the condition list by `delta` (wrapping), the keyboard stand-in for
/// the hardware's encoder.
pub fn cycleStepCond(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16, delta: i32) void {
    const note = at(midi, step_count, lane, step) orelse return;
    const count: i32 = @typeInfo(Cond).@"enum".fields.len;
    const cur: i32 = @intFromEnum(note.cond);
    note.cond = @enumFromInt(@mod(cur + delta, count));
}

/// Per-step transpose in semitones, 0 on an empty step (nothing to tune).
pub fn stepTune(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16) i8 {
    const note = at(midi, step_count, lane, step) orelse return 0;
    return note.tune;
}

/// Same ±24 semitone range a lane's own pitch param clamps to, so a hit
/// can't be tuned somewhere the lane itself could never reach.
pub fn setStepTune(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16, semis: i32) void {
    if (at(midi, step_count, lane, step)) |note| note.tune = @intCast(std.math.clamp(semis, -24, 24));
}

pub fn nudgeStepTune(midi: []const []?MidiNote, step_count: u16, lane: u8, step: u16, delta: i32) void {
    setStepTune(midi, step_count, lane, step, @as(i32, stepTune(midi, step_count, lane, step)) + delta);
}

/// Steps lane `l` actually loops over inside a `pattern_len`-long pattern:
/// its own `lane_len` entry when that's set and fits, else the whole
/// pattern. The audio thread reads this every step boundary, so it stays
/// branch-cheap and never touches storage it doesn't have.
pub fn laneSteps(lane_len: []const u16, lane: u8, pattern_len: u16) u16 {
    if (lane >= lane_len.len or pattern_len == 0) return @max(pattern_len, 1);
    const own = lane_len[lane];
    if (own == 0 or own > pattern_len) return pattern_len;
    return @max(own, 1);
}

/// Set lane `l`'s own loop length; 0 (or anything past the pattern) goes
/// back to following the pattern.
pub fn setLaneLen(lane_len: []u16, step_count: u16, lane: u8, len: u16) void {
    if (lane >= lane_len.len) return;
    lane_len[lane] = if (len >= step_count) 0 else len;
}

/// Nudge lane `l`'s loop length, treating "follows the pattern" as the full
/// length so stepping down from it lands one below rather than jumping to 1.
pub fn nudgeLaneLen(lane_len: []u16, step_count: u16, lane: u8, delta: i32) void {
    if (lane >= lane_len.len) return;
    const cur: i32 = laneSteps(lane_len, lane, step_count);
    setLaneLen(lane_len, step_count, lane, @intCast(std.math.clamp(cur + delta, 1, step_count)));
}

// ---------------------------------------------------------------------------
// Whole-grid and whole-lane edits (the `:clear`/`:humanize`/`:euclid`/… family)
// ---------------------------------------------------------------------------

/// Wipe every lane's row. Returns the total hit count removed, for the
/// caller's status line.
pub fn clearGrid(midi: []const []?MidiNote) u32 {
    var n: u32 = 0;
    for (midi) |row| {
        for (row) |slot| {
            if (slot != null) n += 1;
        }
        @memset(row, null);
    }
    return n;
}

/// Jitter every active hit's velocity by ±`amount_pct`% (relative, clamped
/// to 1..127), 0-100. Timing stays exactly on-grid: a hit has only an integer
/// step, no fractional offset to jitter, so unlike `PatternPlayer.humanize`
/// this only ever touches feel via dynamics.
pub fn humanizeVelocity(midi: []const []?MidiNote, amount_pct: f64, seed: u64) void {
    if (!std.math.isFinite(amount_pct)) return;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const frac: f32 = @floatCast(std.math.clamp(amount_pct, 0.0, 100.0) / 100.0);
    for (midi) |row| {
        for (row) |*slot| {
            if (slot.*) |*note| {
                if (note.velocity == 0) continue;
                const dv = (rand.float(f32) * 2.0 - 1.0) * frac;
                const v = @as(f32, @floatFromInt(note.velocity)) * (1.0 + dv);
                note.velocity = @intFromFloat(std.math.clamp(@round(v), 1.0, vel_full));
            }
        }
    }
}

/// Scale every hit's velocity so the loudest lands at `vel_full`, keeping the
/// pattern's internal dynamics. No-op when it already peaks. Returns the
/// count touched.
pub fn normalizeVelocity(midi: []const []?MidiNote) u32 {
    var peak: u8 = 0;
    for (midi) |row| {
        for (row) |slot| {
            if (slot) |note| peak = @max(peak, @as(u8, note.velocity));
        }
    }
    if (peak == 0 or peak == vel_full) return 0;
    const gain = @as(f32, @floatFromInt(vel_full)) / @as(f32, @floatFromInt(peak));
    var touched: u32 = 0;
    for (midi) |row| {
        for (row) |*slot| {
            if (slot.*) |*note| {
                const v = @as(f32, @floatFromInt(note.velocity)) * gain;
                note.velocity = @intFromFloat(std.math.clamp(@round(v), 1.0, @as(f32, vel_full)));
                touched += 1;
            }
        }
    }
    return touched;
}

/// Replace one lane's row with a Euclidean rhythm: `pulses` full-velocity
/// hits spread as evenly as possible across the pattern (the Bresenham
/// formulation of Bjorklund's algorithm - onset wherever the running
/// remainder `i*pulses mod steps` wraps), shifted `rotation` steps later so
/// the first hit lands on step `rotation`. 0 pulses clears the row; pulses
/// beyond the step count saturate to every-step.
pub fn euclidLane(midi: []const []?MidiNote, step_count: u16, lane: u8, pulses: u16, rotation: i32) void {
    if (lane >= midi.len or step_count == 0) return;
    const steps: u64 = step_count;
    const k: u64 = @min(pulses, step_count);
    for (midi[lane], 0..) |*note, i| {
        const idx: u64 = @intCast(@mod(@as(i64, @intCast(i)) - rotation, @as(i64, @intCast(steps))));
        const on = k > 0 and (idx * k) % steps < k;
        note.* = if (on) DrumMachine.gridNote(lane, @intCast(i), vel_full) else null;
    }
}

/// Linearly ramp one lane's hit velocities: the row's first hit gets `v0`,
/// the last `v1`, hits between interpolate by step position - a hi-hat build
/// in one call. A lone hit gets `v1` (the ramp's target). Values clamp to
/// 1..127; a silent hit is x/X's job, not velocity 0. Returns the count
/// touched.
pub fn velocityRampLane(midi: []const []?MidiNote, lane: u8, v0: u8, v1: u8) u16 {
    if (lane >= midi.len) return 0;
    var first: ?u16 = null;
    var last: u16 = 0;
    for (midi[lane], 0..) |slot, i| {
        if (slot == null) continue;
        if (first == null) first = @intCast(i);
        last = @intCast(i);
    }
    const lo = first orelse return 0;
    var touched: u16 = 0;
    for (midi[lane], 0..) |*slot, i| {
        if (slot.* == null) continue;
        const t: f32 = if (last > lo)
            @as(f32, @floatFromInt(i - lo)) / @as(f32, @floatFromInt(last - lo))
        else
            1.0;
        const v = @as(f32, @floatFromInt(v0)) + (@as(f32, @floatFromInt(v1)) - @as(f32, @floatFromInt(v0))) * t;
        slot.*.?.velocity = @intFromFloat(std.math.clamp(@round(v), 1.0, 127.0));
        touched += 1;
    }
    return touched;
}

/// Time-mirror (retrograde) the whole grid: every hit's span
/// [step, step+duration) maps to [N-step-duration, N-step), so 1-step hits
/// land on the mirrored slot and longer notes end where they used to begin.
pub fn reverseGrid(midi: []const []?MidiNote, step_count: u16) void {
    if (step_count == 0 or midi.len == 0) return;
    _ = reverseRange(midi, 0, @intCast(midi.len - 1), 0, step_count - 1);
}

/// Rotate one lane's row `delta` steps later in time (negative = earlier),
/// wrapping at the pattern boundary. Hits keep their velocity, pitch and
/// duration; only their grid position moves.
pub fn rotateLane(midi: []const []?MidiNote, lane: u8, delta: i32) void {
    if (lane >= midi.len or midi[lane].len == 0) return;
    const len: i64 = @intCast(midi[lane].len);
    // std.mem.rotate rotates left; right-by-delta == left-by-(-delta mod len)
    std.mem.rotate(?MidiNote, midi[lane], @intCast(@mod(-@as(i64, delta), len)));
    for (midi[lane], 0..) |*slot, i| {
        if (slot.*) |*n| n.step = @intCast(i);
    }
}

/// Move every active hit in a rectangular selection. Returns null when any
/// hit would leave the grid, otherwise the number moved.
pub fn shiftRange(midi: []const []?MidiNote, step_count: u16, row_lo: u8, row_hi: u8, step_lo: u16, step_hi: u16, drow: i32, dstep: i32) ?u32 {
    for (row_lo..@as(usize, row_hi) + 1) |row| {
        for (step_lo..@as(usize, step_hi) + 1) |step| {
            if (midi[row][step] == null) continue;
            const dst_row = @as(i32, @intCast(row)) + drow;
            const dst_step = @as(i32, @intCast(step)) + dstep;
            if (dst_row < 0 or dst_row >= midi.len or dst_step < 0 or dst_step >= step_count) return null;
        }
    }

    var moved: u32 = 0;
    var ri: i32 = if (drow > 0) row_hi else row_lo;
    const row_end: i32 = if (drow > 0) @as(i32, row_lo) - 1 else @as(i32, row_hi) + 1;
    const row_inc: i32 = if (drow > 0) -1 else 1;
    while (ri != row_end) : (ri += row_inc) {
        var si: i32 = if (dstep > 0) step_hi else step_lo;
        const step_end: i32 = if (dstep > 0) @as(i32, step_lo) - 1 else @as(i32, step_hi) + 1;
        const step_inc: i32 = if (dstep > 0) -1 else 1;
        while (si != step_end) : (si += step_inc) {
            const src_row: usize = @intCast(ri);
            const src_step: usize = @intCast(si);
            if (midi[src_row][src_step] == null) continue;
            const dst_row: usize = @intCast(ri + drow);
            const dst_step: usize = @intCast(si + dstep);
            midi[dst_row][dst_step] = midi[src_row][src_step];
            if (midi[dst_row][dst_step]) |*note| {
                note.pitch = @intCast(dst_row);
                note.step = @intCast(dst_step);
                moved += 1;
            }
            if (src_row != dst_row or src_step != dst_step) midi[src_row][src_step] = null;
        }
    }
    return moved;
}

/// Mirror selected cells in time, preserving every per-hit parameter.
pub fn reverseRange(midi: []const []?MidiNote, row_lo: u8, row_hi: u8, step_lo: u16, step_hi: u16) u32 {
    var moved: u32 = 0;
    for (row_lo..@as(usize, row_hi) + 1) |row| {
        const cells = midi[row][step_lo .. @as(usize, step_hi) + 1];
        std.mem.reverse(?MidiNote, cells);
        // A nested hit can belong before an earlier mirrored head. Only
        // move it later on collision. The first slot past all placed heads
        // is at most i, so we never overwrite an unprocessed attack.
        var next: usize = 0;
        for (cells, 0..) |*cell, i| {
            var note = cell.* orelse continue;
            cell.* = null;
            const start = i + 1 -| @max(1, note.duration_steps);
            const dst = if (cells[start] == null) start else next;
            note.step = @intCast(step_lo + dst);
            cells[dst] = note;
            next = @max(next, dst + 1);
            moved += 1;
        }
    }
    return moved;
}

/// Mirror selected cells across their row band, preserving hit parameters.
pub fn invertRange(midi: []const []?MidiNote, row_lo: u8, row_hi: u8, step_lo: u16, step_hi: u16) u32 {
    var moved: u32 = 0;
    var lo = row_lo;
    var hi = row_hi;
    while (lo <= hi) : ({
        lo += 1;
        hi -|= 1;
    }) {
        for (step_lo..@as(usize, step_hi) + 1) |step| {
            std.mem.swap(?MidiNote, &midi[lo][step], &midi[hi][step]);
            if (midi[lo][step]) |*note| {
                note.pitch = @intCast(lo);
                moved += 1;
            }
            if (hi != lo) if (midi[hi][step]) |*note| {
                note.pitch = @intCast(hi);
                moved += 1;
            };
        }
    }
    return moved;
}

// ---------------------------------------------------------------------------
// Step scheduling (audio thread)
// ---------------------------------------------------------------------------

/// Does `note` fire on this pass? Probability and condition are ANDed,
/// Elektron-style: a `1:4` note at 70% fires on every fourth pass, and then
/// only seven times in ten.
///
/// `pass` counts completed loops through the lane that owns the note, so a
/// lane with its own shorter length counts its own repeats rather than the
/// pattern's. `step_k` is the absolute step, which is what makes the dice
/// roll vary from one pass to the next.
pub fn trigFires(note: MidiNote, lane: u8, step_k: u64, pass: u64, fill_on: bool) bool {
    if (!note.cond.holds(pass, fill_on)) return false;
    if (note.prob >= 100) return true;
    if (note.prob == 0) return false;
    return rollPercent(step_k, lane) < note.prob;
}

/// A 0-99 roll from the absolute step and the lane. SplitMix64's finalizer
/// over the two: no state to carry on the audio thread, and replaying the
/// same stretch of transport gives the same pattern back rather than a
/// different one every time the UI redraws.
fn rollPercent(step_k: u64, lane: u8) u8 {
    var z: u64 = step_k *% 0x9E3779B97F4A7C15 +% (@as(u64, lane) *% 0xBF58476D1CE4E5B9);
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    z ^= z >> 31;
    return @intCast(z % 100);
}

/// Render each lane up to the exact frame where a new hit can cut it.
/// A single block may contain several retriggers. Starting all voices
/// before mixing discards earlier hits and cuts a ringing pad too soon.
const Mix = struct {
    buf: []f32,
    lanes: usize,
    frame_offset: u32,
    rendered: [DrumMachine.max_pads]u32 = @splat(0),

    fn through(self: *Mix, grid: anytype, lane: u8, end: u32) void {
        const start = self.rendered[lane];
        if (start >= end) return;
        grid.renderLane(lane, self.buf[start * 2 .. end * 2], start * 2);
        self.rendered[lane] = end;
    }
};

/// The caller holds the machine's sample lock for scheduling and mixing.
pub fn scanBlock(self: anytype, lane_len: []const u16, lane_count: usize, buf: []f32, frame_offset: u32) void {
    const frames: u32 = @intCast(buf.len / 2);
    var mix: Mix = .{ .buf = buf, .lanes = lane_count, .frame_offset = frame_offset };
    if (self.transport.playing) scanSteps(self, lane_len, lane_count, frames, &mix);
    for (0..lane_count) |l| mix.through(self, @intCast(l), frames);
}

fn scanSteps(self: anytype, lane_len: []const u16, lane_count: usize, frames: u32, mix: *Mix) void {
    const position = self.transport.position_frames +| mix.frame_offset;
    const pos_f = @as(f64, @floatFromInt(position));
    const steps_per_beat = if (self.song_mode) self.song_steps_per_beat else self.steps_per_beat;
    const step_beats = 1.0 / @as(f64, @floatFromInt(@max(steps_per_beat, 1)));
    const swing_pct = self.swing.load(.monotonic);
    var rank = self.next_step_k;

    // A tempo change alters the length of future steps only.
    const step = self.transport.beatsAtFrames(position) / step_beats;
    const tolerance: f64 = @floatFromInt(@max(2, steps_per_beat / 2));
    if (position != self.last_pos_frames or @abs(@as(f64, @floatFromInt(rank)) - step) > tolerance) {
        // Swing can put a sorted tick one rank late, and microtiming
        // can delay it another half step. Check the actual onset below.
        rank = @as(u64, @intFromFloat(step)) -| 1;
        // Hits scheduled off the old position belong to a timeline that no
        // longer runs; dropping them is what a seek does to a roll's tail.
        for (&self.rolls) |*r| r.* = null;
    }
    // A one-block loop starts every pass at the same frame.
    self.last_pos_frames = position +| frames;

    // "Could" rather than "does": a step's own `micro` can pull a hit up to
    // half a step ahead of its boundary, so a step whose boundary is still in
    // the future has to be considered early. The hits themselves are emitted
    // by `drainRolls` once their real positions land in a block.
    // framesAtBeats saturates at the last frame. The scan must too.
    const end: f64 = @floatFromInt(self.last_pos_frames);
    while (true) {
        const step_k = swingStep(rank, steps_per_beat, swing_pct);
        const fire_beat = @as(f64, @floatFromInt(step_k)) * step_beats + swingDelay(step_k, step_beats, steps_per_beat, swing_pct);
        const max_early = step_beats * 0.5;
        const earliest: f64 = @floatFromInt(self.transport.framesAtBeats(fire_beat - max_early));
        if (earliest >= end) break;
        // A roll on another lane may choke a note we haven't scheduled yet.
        if (earliest > pos_f) drainInto(self, pos_f, frames, earliest, mix);

        if (self.song_mode) {
            fireSongStep(self, lane_len, lane_count, step_k, fire_beat, rank, swing_pct);
        } else {
            // Each lane wraps at its own length, so rows can run out of phase
            // with each other; the UI playhead still follows the pattern's
            // own length.
            const fill_on = self.fill_on.load(.monotonic);
            for (0..lane_count) |l| {
                const len = laneSteps(lane_len, @intCast(l), self.step_count);
                const idx: u16 = @intCast(step_k % len);
                const note = self.midi[l][idx] orelse continue;
                if (!trigFires(note, @intCast(l), step_k, step_k / len, fill_on)) continue;
                self.scheduleNote(@intCast(l), note, fire_beat, step_beats);
            }
            self.current_step.store(@intCast(step_k % self.step_count), .monotonic);
        }
        fireRepeats(self, lane_count, step_k, steps_per_beat, fire_beat, step_beats);
        rank += 1;
    }

    drainInto(self, pos_f, frames, end, mix);
    self.next_step_k = rank;
}

/// Schedule every held lane of a live `NoteRepeat` on each sixteenth, through
/// the same path as a pattern hit, so repeats land on the swung grid and cut
/// a ringing hit the way the pattern's own would.
fn fireRepeats(self: anytype, lane_count: usize, step_k: u64, steps_per_beat: u8, fire_beat: f64, step_beats: f64) void {
    const repeat = self.repeat;
    if (repeat.mask == 0) return;
    const span = @max(@as(u8, 1), steps_per_beat / 4);
    if (step_k % span != 0) return;
    var mask = repeat.mask;
    while (mask != 0) : (mask &= mask - 1) {
        const lane: u8 = @intCast(@ctz(mask));
        if (lane >= lane_count) break;
        // Offset from the pattern's own lanes, so a repeat's roll is not the
        // same draw as a programmed step on that pad.
        if (repeat.prob < 100 and rollPercent(step_k, lane +% 128) >= repeat.prob) continue;
        self.scheduleNote(lane, .{ .pitch = 0, .step = 0, .duration_steps = span, .velocity = repeat.velocity }, fire_beat, step_beats);
    }
}

/// A swung sixteenth can land after several finer ticks. Visit those
/// ticks first without changing their times, note indices or probabilities.
fn swingStep(rank: u64, steps_per_beat: u8, percent: f32) u64 {
    const span = @max(@as(u8, 1), steps_per_beat / 4);
    const offset = rank % (2 * span);
    if (offset < span or percent == 50) return rank;
    const delay = swingDelay(span, 1, steps_per_beat, percent);
    const skipped = @as(u64, @intFromFloat(@ceil(delay))) -| 1;
    if (offset < span + skipped) return rank + 1;
    if (offset == span + skipped) return rank - skipped;
    return rank;
}

fn swingDelay(step: u64, tick_duration: f64, steps_per_beat: u8, percent: f32) f64 {
    const ticks_per_sixteenth = @max(@as(u8, 1), steps_per_beat / 4);
    if (step % ticks_per_sixteenth != 0 or (step / ticks_per_sixteenth) & 1 == 0) return 0;
    return tick_duration * ticks_per_sixteenth * @as(f64, percent - 50.0) / 50.0;
}

fn checkStepLoop(comptime Grid: type, mapped: bool) !void {
    const allocator = std.testing.allocator;
    var transport: @import("../transport.zig").Transport = .{
        .sample_rate = 48_000,
        .tempo_bpm = 120,
        .playing = true,
        .loop_enabled = true,
    };
    if (mapped) transport.setTempoPoint(.{ .beat = 1, .bpm = 60 });
    transport.loop_start_frames = if (mapped) 168_000 else 96_000;
    transport.loop_end_frames = transport.loop_start_frames + 128;
    transport.seekFrames(transport.loop_start_frames);
    var grid = try Grid.init(allocator, 48_000, &transport);
    defer grid.deinit();
    const samples = try allocator.alloc(f32, 32);
    @memset(samples, 0.5);
    if (Grid == DrumMachine) grid.setPadSamples(0, samples, "rim") else grid.setSamples(samples, "rim");
    grid.setStepCount(128);
    grid.toggleStep(0, 0);
    for (0..3) |pass| {
        var block = [_]f32{0} ** 256;
        grid.processBlock(&block);
        if (std.mem.allEqual(f32, block[0..64], 0)) {
            if (pass == 0) return error.MissedSeek;
            return error.MissedWrap;
        }
        try std.testing.expect(std.mem.allEqual(f32, block[64..], 0));
        transport.advance(128);
        try std.testing.expectEqual(transport.loop_start_frames, transport.position_frames);
    }
}

test "slicer step zero repeats on a 128-frame loop after a mapped seek" {
    try checkStepLoop(@import("slicer.zig").Slicer, true);
}

test "slicer step zero repeats on a 128-frame loop at constant tempo" {
    try checkStepLoop(@import("slicer.zig").Slicer, false);
}

test "drum step zero repeats on a 128-frame loop after a mapped seek" {
    try checkStepLoop(DrumMachine, true);
}

test "drum step zero repeats on a 128-frame loop at constant tempo" {
    try checkStepLoop(DrumMachine, false);
}

fn checkDelayedSeek(comptime Grid: type, swing: f32, micro: i32, onset: u64) !void {
    const allocator = std.testing.allocator;
    var transport: @import("../transport.zig").Transport = .{ .sample_rate = 48_000, .playing = true };
    var grid = try Grid.init(allocator, 48_000, &transport);
    defer grid.deinit();
    const samples = try allocator.alloc(f32, 32);
    @memset(samples, 0.5);
    if (Grid == DrumMachine) grid.setPadSamples(0, samples, "rim") else grid.setSamples(samples, "rim");
    grid.toggleStep(0, 8);
    grid.setSwing(swing);
    grid.setStepMicro(0, 8, micro);
    for ([_]u64{ onset + 1, onset, onset - 17 }) |position| {
        transport.seekFrames(position);
        var block = [_]f32{0} ** 256;
        grid.processBlock(&block);
        if (position > onset) {
            try std.testing.expect(std.mem.allEqual(f32, &block, 0));
        } else {
            const offset = (onset - position) * 2;
            try std.testing.expect(std.mem.allEqual(f32, block[0..offset], 0));
            try std.testing.expect(!std.mem.allEqual(f32, block[offset..][0..64], 0));
        }
    }
}

test "step grid seek includes swung and delayed drum attacks" {
    try checkDelayedSeek(DrumMachine, 75, 0, 9000);
    try checkDelayedSeek(DrumMachine, 50, 40, 6300);
}

test "step grid seek includes swung and delayed slicer attacks" {
    const Slicer = @import("slicer.zig").Slicer;
    try checkDelayedSeek(Slicer, 50, 40, 6300);
    try checkDelayedSeek(Slicer, 75, 0, 9000);
}

fn checkSongOffset(comptime Grid: type, micro: i8, target: u64) !void {
    const allocator = std.testing.allocator;
    var transport: @import("../transport.zig").Transport = .{ .sample_rate = 48_000, .playing = true };
    var grid = try Grid.init(allocator, 48_000, &transport);
    defer grid.deinit();
    const samples = try allocator.alloc(f32, 32);
    @memset(samples, 0.5);
    if (Grid == DrumMachine) grid.setPadSamples(0, samples, "rim") else grid.setSamples(samples, "rim");
    grid.toggleStep(0, 1);
    grid.setStepMicro(0, 1, micro);
    grid.setSongClips(&.{.{
        .start_step = 0,
        .span_steps = 32,
        .step_count = grid.step_count,
        .steps_per_beat = 4,
        .midi = try Grid.dupeMidi(allocator, &grid.midi),
    }}, 32, 32);
    grid.song_mode = true;
    for ([_]u64{ 0, target - 40 }) |start| {
        grid.resetAll();
        transport.seekFrames(start);
        while (transport.position_frames <= target) : (transport.advance(128)) {
            var block = [_]f32{0} ** 256;
            grid.processBlock(&block);
            const offset = @as(usize, @min(128, target - transport.position_frames)) * 2;
            try std.testing.expect(std.mem.allEqual(f32, block[0..offset], 0));
            if (offset < block.len) try std.testing.expect(!std.mem.allEqual(f32, block[offset..], 0));
        }
    }
}

test "step grid song timing uses the drum clip step for early hits" {
    try checkSongOffset(DrumMachine, -50, 3000);
}

test "step grid song timing uses the slicer clip step for late hits" {
    try checkSongOffset(@import("slicer.zig").Slicer, 50, 9000);
}

test "step grid song timing keeps dense hits before a coarse clip" {
    const allocator = std.testing.allocator;
    var transport: @import("../transport.zig").Transport = .{ .sample_rate = 48_000, .playing = true };
    var grid = try DrumMachine.init(allocator, 48_000, &transport);
    defer grid.deinit();
    const samples = try allocator.alloc(f32, 32);
    @memset(samples, 0.5);
    grid.setPadSamples(0, samples, "rim");
    for (4..8) |step| grid.toggleStep(0, @intCast(step));
    const dense = try DrumMachine.dupeMidi(allocator, &grid.midi);
    grid.clearPad(0);
    grid.toggleStep(0, 0);
    grid.setStepMicro(0, 0, -30);
    grid.setSongClips(&.{
        .{ .start_step = 0, .span_steps = 8, .step_count = grid.step_count, .steps_per_beat = 32, .midi = dense },
        .{ .start_step = 8, .span_steps = 8, .step_count = grid.step_count, .steps_per_beat = 4, .midi = try DrumMachine.dupeMidi(allocator, &grid.midi) },
    }, 16, 32);
    grid.song_mode = true;
    var out = [_]f32{0} ** (6144 * 2);
    for (0..48) |block| {
        grid.processBlock(out[block * 256 ..][0..256]);
        transport.advance(128);
    }
    for ([_]usize{ 3000, 3750, 4200, 4500, 5250 }) |frame|
        try std.testing.expect(!std.mem.allEqual(f32, out[frame * 2 ..][0..64], 0));
}

fn checkSongSeek(resolution: u8, frame: u64, step: u16) !void {
    const allocator = std.testing.allocator;
    var transport: @import("../transport.zig").Transport = .{ .sample_rate = 48_000, .playing = true, .position_frames = frame };
    var grid = try DrumMachine.init(allocator, 48_000, &transport);
    defer grid.deinit();
    const samples = try allocator.alloc(f32, 32);
    @memset(samples, 0.5);
    grid.setPadSamples(0, samples, "rim");
    grid.toggleStep(0, step);
    grid.setSongClips(&.{.{
        .start_step = 0,
        .span_steps = std.math.maxInt(u32),
        .step_count = grid.step_count,
        .steps_per_beat = resolution,
        .midi = try DrumMachine.dupeMidi(allocator, &grid.midi),
    }}, std.math.maxInt(u32), 32);
    grid.song_mode = true;
    var out = [_]f32{0} ** 256;
    grid.processBlock(&out);
    try std.testing.expect(!std.mem.allEqual(f32, out[0..64], 0));
}

test "step grid song timing keeps triplets between song ticks" {
    try checkSongSeek(3, 8000, 1);
}

test "step grid stops scanning at the last transport frame" {
    var transport: @import("../transport.zig").Transport = .{
        .sample_rate = 48_000,
        .playing = true,
        .position_frames = std.math.maxInt(u64) - 1,
    };
    var grid = try DrumMachine.init(std.testing.allocator, 48_000, &transport);
    defer grid.deinit();
    var out = [_]f32{0} ** (@import("../core/types.zig").max_block_frames * 2);
    grid.processBlock(&out);
    try std.testing.expectEqual(std.math.maxInt(u64), grid.last_pos_frames);
}

test "step grid song timing handles long clips without overflowing scaled ticks" {
    try checkSongSeek(32, 134_217_728 * 750, 0);
}

test "swing delays off-beat sixteenths at canonical tick resolution" {
    const order = [_]u64{ 7, 9, 10, 8, 11, 12 };
    for (order, 7..) |index, rank| try std.testing.expectEqual(index, swingStep(rank, 32, 65));
    try std.testing.expectApproxEqAbs(@as(f64, 3000), swingDelay(8, 750, 32, 75), 1e-9);
    try std.testing.expectEqual(@as(f64, 0), swingDelay(1, 750, 32, 75));
}

/// A clip may use a different subdivision from the song. Schedule its
/// attacks in the window between successive scan boundaries, so even a
/// half-step shift uses no extra queue space on neighboring dense clips.
fn fireSongStep(self: anytype, lane_len: []const u16, lane_count: usize, step_k: u64, fire_beat: f64, rank: u64, swing: f32) void {
    const spb = self.song_steps_per_beat;
    const tick = 1.0 / @as(f64, @floatFromInt(spb));
    const next = swingStep(rank + 1, spb, swing);
    const lo = fire_beat - tick * 0.5;
    const hi = (@as(f64, @floatFromInt(next)) - 0.5) * tick + swingDelay(next, tick, spb, swing);
    const max_swing = swingDelay(@max(1, spb / 4), tick, spb, swing);
    const fill_on = self.fill_on.load(.monotonic);
    var indicator: u16 = @intCast(step_k % self.step_count);
    for (self.song_clips[0..self.song_clip_count]) |*clip| {
        if (clip.step_count == 0) continue;
        const end = @min(clip.start_step +| clip.span_steps, self.song_length_steps);
        const resolution = @max(1, clip.steps_per_beat);
        const step_beats = 1.0 / @as(f64, @floatFromInt(resolution));
        const start = @as(f64, @floatFromInt(clip.start_step)) * tick;
        const aligned = resolution == spb;
        var local: u64 = if (aligned) blk: {
            if (step_k < clip.start_step or step_k >= end) continue;
            break :blk step_k - clip.start_step;
        } else blk: {
            if (hi + step_beats * 0.5 < start or lo - max_swing - step_beats * 0.5 >= @as(f64, @floatFromInt(end)) * tick) continue;
            break :blk @intFromFloat(@max(0, (lo - max_swing - start) / step_beats - 0.5));
        };
        while (true) : (local += 1) {
            const scaled = local * spb;
            const key = clip.start_step + scaled / resolution;
            if (key >= end) break;
            const nominal = start + @as(f64, @floatFromInt(local)) * step_beats;
            if (!aligned and nominal > hi + step_beats * 0.5) break;
            const delay = if (scaled % resolution == 0) swingDelay(key, tick, spb, swing) else 0;
            const onset = if (aligned) fire_beat else nominal + delay;
            if (key == step_k) indicator = @intCast(local % clip.step_count);
            for (0..lane_count) |l| {
                const len = laneSteps(lane_len, @intCast(l), clip.step_count);
                const note = clip.midi[l][local % len] orelse continue;
                if (!aligned) {
                    const beat = hitBeat(note, onset, step_beats);
                    if (beat < lo or beat >= hi) continue;
                }
                if (!trigFires(note, @intCast(l), key, local / len, fill_on)) continue;
                self.scheduleNote(@intCast(l), note, onset, step_beats);
            }
            if (aligned) break;
        }
    }
    if (step_k < self.song_length_steps) self.current_step.store(indicator, .monotonic);
}

fn hitBeat(note: MidiNote, step_beat: f64, step_beats: f64) f64 {
    return @max(0, step_beat + step_beats * @as(f64, @floatFromInt(note.micro)) / 100.0);
}

/// Schedule `note` on lane `l`. Swing and microtiming shift the
/// onset in beats, and a roll spreads further hits
/// across the full note duration. Nothing is emitted here - `drainRolls`
/// does that once the hits' real positions land inside a block, which is what
/// lets a hit sit before its own step boundary or after the block that
/// scheduled it.
///
/// A gated lane stops where its step does (a roll's hits stop where the next
/// one starts) instead of ringing over the steps after it; a latched one-shot
/// ignores this and plays its region out. See `pad.Voice.hold_frames`.
pub fn scheduleNote(self: anytype, l: u8, note: MidiNote, step_beat: f64, step_beats: f64) void {
    const hits: u8 = @max(note.retrig, 1);
    const duration = step_beats * @as(f64, @floatFromInt(@max(note.duration_steps, 1)));
    var hit: DrumMachine.Roll.Hit = .{
        .remaining = hits,
        .beat = hitBeat(note, step_beat, step_beats),
        .interval_beats = duration / @as(f64, @floatFromInt(hits)),
        .vel = DrumMachine.velGain(note.velocity),
        .tune = note.tune,
    };
    hit.updateTime(self.transport);
    if (hit.next_pos < @as(f64, @floatFromInt(self.transport.position_frames))) return;
    const lane = if (self.rolls[l]) |*r| r else {
        self.rolls[l] = .{ .current = hit };
        return;
    };
    // A new onset cuts off later subdivisions, never an unplayed note.
    if (hit.next_pos <= lane.current.next_pos) {
        if (lane.current.started or hit.next_pos == lane.current.next_pos) {
            lane.current = hit;
            return;
        }
        std.mem.swap(DrumMachine.Roll.Hit, &hit, &lane.current);
    }
    for (&lane.queued) |*slot| {
        if (slot.* == null or hit.next_pos == slot.*.?.next_pos) {
            slot.* = hit;
            return;
        }
        if (hit.next_pos < slot.*.?.next_pos) std.mem.swap(DrumMachine.Roll.Hit, &hit, &slot.*.?);
    }
}

/// Emit every scheduled hit landing in `[pos_f, pos_f + frames)`. A hit that
/// the block already passed by a hair (a resync, or a `micro` shift that put
/// it just behind the playhead) is clamped to the block start rather than
/// lost; one further back than a whole block is a seek having jumped over it,
/// and is dropped instead of dumped on the boundary.
pub fn drainRolls(self: anytype, pos_f: f64, frames: u32) void {
    drainInto(self, pos_f, frames, pos_f + @as(f64, @floatFromInt(frames)), null);
}

fn drainInto(self: anytype, pos_f: f64, frames: u32, end: f64, mix: ?*Mix) void {
    // Chokes follow time, even when the later hit has a lower pad number.
    while (true) {
        var next = end;
        for (&self.rolls) |*slot| {
            if (slot.*) |*roll| next = @min(next, roll.current.next_pos);
        }
        if (next >= end) break;
        const off: u32 = @intFromFloat(@max(0, next - pos_f));
        for (&self.rolls, 0..) |*slot, l| {
            const lane = if (slot.*) |*r| r else continue;
            const roll = &lane.current;
            if (roll.next_pos != next) continue;
            if (next >= pos_f - @as(f64, @floatFromInt(frames))) {
                if (mix) |m| {
                    const group = self.choke_group[l];
                    if (group == 0) {
                        m.through(self, @intCast(l), off);
                    } else {
                        for (self.choke_group[0..m.lanes], 0..) |g, i| {
                            if (g == group) m.through(self, @intCast(i), off);
                        }
                    }
                }
                self.chokeTriggerTuned(@intCast(l), roll.vel, if (mix == null) off else 0, roll.tune, roll.hold);
            }
            roll.started = true;
            roll.remaining -= 1;
            if (roll.remaining > 0) {
                roll.beat += roll.interval_beats;
                roll.updateTime(self.transport);
            }
            if (lane.queued[0]) |hit| {
                if (roll.remaining == 0 or roll.next_pos >= hit.next_pos) {
                    roll.* = hit;
                    lane.queued = .{ lane.queued[1], null };
                    continue;
                }
            }
            if (roll.remaining == 0) slot.* = null;
        }
    }
}

test "an empty step reads back its neutral default and ignores every setter" {
    var row = [_]?MidiNote{null} ** 4;
    var grid = [_][]?MidiNote{&row};

    try std.testing.expect(!stepActive(&grid, 4, 0, 0));
    try std.testing.expectEqual(@as(u8, vel_full), stepVel(&grid, 4, 0, 0));
    try std.testing.expectEqual(@as(u8, 100), stepProb(&grid, 4, 0, 0));
    try std.testing.expectEqual(@as(i8, 0), stepMicro(&grid, 4, 0, 0));
    try std.testing.expectEqual(@as(u8, 0), stepRetrig(&grid, 4, 0, 0));
    try std.testing.expectEqual(Cond.always, stepCond(&grid, 4, 0, 0));
    try std.testing.expectEqual(@as(i8, 0), stepTune(&grid, 4, 0, 0));

    // Nothing to edit on an empty step: every setter is a no-op rather than
    // materialising a note out of a parameter change.
    setStepVel(&grid, 4, 0, 0, 64);
    setStepProb(&grid, 4, 0, 0, 25);
    cycleStepRetrig(&grid, 4, 0, 0);
    cycleStepCond(&grid, 4, 0, 0, 1);
    try std.testing.expect(!stepActive(&grid, 4, 0, 0));
}

test "step edits clamp to their range and cycles wrap" {
    var row = [_]?MidiNote{null} ** 4;
    var grid = [_][]?MidiNote{&row};

    toggleStep(&grid, 4, 0, 1);
    try std.testing.expect(stepActive(&grid, 4, 0, 1));
    try std.testing.expectEqual(@as(u8, vel_full), stepVel(&grid, 4, 0, 1));

    setStepVel(&grid, 4, 0, 1, 200);
    try std.testing.expectEqual(@as(u8, vel_full), stepVel(&grid, 4, 0, 1));
    nudgeStepVel(&grid, 4, 0, 1, -500);
    try std.testing.expectEqual(@as(u8, 1), stepVel(&grid, 4, 0, 1));

    setStepProb(&grid, 4, 0, 1, 500);
    try std.testing.expectEqual(@as(u8, 100), stepProb(&grid, 4, 0, 1));
    cycleStepProb(&grid, 4, 0, 1);
    try std.testing.expectEqual(@as(u8, 75), stepProb(&grid, 4, 0, 1));

    nudgeStepMicro(&grid, 4, 0, 1, -900);
    try std.testing.expectEqual(@as(i8, -50), stepMicro(&grid, 4, 0, 1));
    nudgeStepTune(&grid, 4, 0, 1, 900);
    try std.testing.expectEqual(@as(i8, 24), stepTune(&grid, 4, 0, 1));
    setStepRetrig(&grid, 4, 0, 1, 99);
    try std.testing.expectEqual(@as(u8, 8), stepRetrig(&grid, 4, 0, 1));

    // Walking the condition list backwards from `always` wraps to the last
    // entry rather than going negative.
    cycleStepCond(&grid, 4, 0, 1, -1);
    const last: Cond = @enumFromInt(@typeInfo(Cond).@"enum".fields.len - 1);
    try std.testing.expectEqual(last, stepCond(&grid, 4, 0, 1));

    toggleStep(&grid, 4, 0, 1);
    try std.testing.expect(!stepActive(&grid, 4, 0, 1));

    // Out-of-range lanes and steps are silently ignored, not clamped onto a
    // neighbouring cell.
    toggleStep(&grid, 4, 9, 0);
    toggleStep(&grid, 4, 0, 99);
    try std.testing.expect(!stepActive(&grid, 4, 0, 0));
}

test "reverseGrid keeps attacks that share an end step" {
    var row = [_]?MidiNote{null} ** 8;
    var grid = [_][]?MidiNote{&row};
    row[1] = .{ .pitch = 0, .step = 1, .duration_steps = 5, .tune = -3 };
    row[4] = .{ .pitch = 0, .step = 4, .duration_steps = 2, .retrig = 3 };
    reverseGrid(&grid, 8);
    try std.testing.expectEqual(3, row[2].?.retrig);
    try std.testing.expect(row[3] != null);
    try std.testing.expectEqual(-3, row[3].?.tune);
    try std.testing.expectEqual(3, row[3].?.step);
}

test "reverseRange mirrors nested hits at their distinct ends" {
    var row = [_]?MidiNote{null} ** 10;
    var grid = [_][]?MidiNote{&row};
    row[1] = .{ .pitch = 0, .step = 1, .duration_steps = 8 };
    row[3] = .{ .pitch = 0, .step = 3 };
    const original = row;
    try std.testing.expectEqual(2, reverseRange(&grid, 0, 0, 1, 8));
    try std.testing.expect(row[1] != null);
    try std.testing.expectEqual(6, row[6].?.step);
    try std.testing.expectEqual(2, reverseRange(&grid, 0, 0, 1, 8));
    try std.testing.expectEqualDeep(original, row);
}

test "range shift skips blank cells whose destination is outside the grid" {
    var row = [_]?MidiNote{ null, .{ .pitch = 0, .step = 1 }, null, null };
    var grid = [_][]?MidiNote{&row};

    try std.testing.expectEqual(@as(?u32, 1), shiftRange(&grid, 4, 0, 0, 0, 1, 0, -1));
    try std.testing.expect(grid[0][0] != null);
    try std.testing.expect(grid[0][1] == null);
}

test "a lane loop length of 0 or past the pattern follows the pattern" {
    var lens = [_]u16{ 0, 4, 32 };

    try std.testing.expectEqual(@as(u16, 16), laneSteps(&lens, 0, 16));
    try std.testing.expectEqual(@as(u16, 4), laneSteps(&lens, 1, 16));
    try std.testing.expectEqual(@as(u16, 16), laneSteps(&lens, 2, 16));
    try std.testing.expectEqual(@as(u16, 16), laneSteps(&lens, 9, 16));

    // Setting the full pattern length means "follow the pattern", stored as 0.
    setLaneLen(&lens, 16, 1, 16);
    try std.testing.expectEqual(@as(u16, 0), lens[1]);

    // Nudging down from "follows the pattern" lands one below the full
    // length instead of jumping to 1.
    nudgeLaneLen(&lens, 16, 1, -1);
    try std.testing.expectEqual(@as(u16, 15), lens[1]);
}
