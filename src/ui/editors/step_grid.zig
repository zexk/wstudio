//! Shared step-grid math between editors/drum.zig and editors/slicer.zig:
//! cursor clamping, w/b bar jumps, visual-range selection/yank/paste, and
//! the mouse column lookup. Both editors edit an identical (row, step)
//! tick-indexed MIDI grid over an instrument that duck-types
//! toggleStep/stepActive/stepVel/setStepVel (DrumMachine's pads, Slicer's
//! slices) - this file holds the row-agnostic logic so a fix to the range
//! math (the part most prone to off-by-one bugs) lands in both at once.
//! Variant switches and stamp links also span the arrangement. Key
//! dispatch and instrument-specific gestures stay in each editor.
//!
//! Both machines index steps as u16 over unbounded, heap-owned per-row note
//! slices (see dsp/drum_sampler.zig and dsp/slicer.zig), so everything here
//! is shared outright: cursor motion (`moveClamped`/`jumpBar`/
//! `operatorBarForward`/`operatorBarBackward`) stays generic over the
//! pointee's width, and the visual-mode clipboard is one heap-allocated
//! `StepRangeClip` sized to the yanked range's actual width, filled and
//! replayed by `yankRangeDyn`/`pasteRangeDyn`. `doublePattern`'s cap is
//! still an explicit parameter, since each machine passes its own
//! `max_steps`.

const std = @import("std");
const DrumMachine = @import("wstudio").dsp.DrumMachine;
const history = @import("../history.zig");

/// Pads/slices per bank - the row-window unit every step grid pages by, in
/// both frontends (the drum editor re-exports it as `pads_per_bank`, the
/// slicer's fixed 8-row pane is the same bank).
pub const rows_per_bank: usize = 8;

/// First row of a window `banks` banks tall containing `cur_row`. The window
/// always starts on a bank boundary so paging groups stay aligned; how many
/// banks fit is the caller's business (terminal row budget in the TUI, panel
/// height in the GUI).
pub fn bankWindow(cur_row: usize, banks: usize) usize {
    const shown = @max(1, banks);
    return (cur_row / rows_per_bank / shown) * shown * rows_per_bank;
}

/// The five velocity bands a step's stored 0-127 velocity reads as. Both
/// frontends classify hits through this: the TUI prints the band's glyph,
/// the GUI picks a fill color and flags `.accent` with a corner marker.
pub const VelocityBand = enum {
    ghost,
    soft,
    mid,
    hard,
    accent,

    pub fn glyph(self: VelocityBand) u8 {
        return switch (self) {
            .ghost => '.',
            .soft => '-',
            .mid => 'o',
            .hard => 'x',
            .accent => 'X',
        };
    }
};

pub fn velocityBand(vel: u8) VelocityBand {
    return switch (vel) {
        102...127 => .accent,
        76...101 => .hard,
        51...75 => .mid,
        26...50 => .soft,
        else => .ghost,
    };
}

/// The brackets around a TUI cell's velocity glyph, carrying the two bits
/// the glyph has no room for: [ ] plain, ( ) tuned, < > modified (chance, a
/// trig condition, a roll, or a timing shift), { } both. The exact values
/// are on the status line - a 3-column cell can't hold "1:2, 70%, x4, -12%".
/// `live` is false for an empty cell, or one past its row's own loop length
/// which never fires, so those read plain whatever they hold.
pub fn stepBrackets(inst: anytype, row: u8, step: u16, live: bool) [2]u8 {
    if (!live) return .{ '[', ']' };
    const tuned = inst.stepTune(row, step) != 0;
    const modified = inst.stepProb(row, step) != 100 or
        inst.stepCond(row, step) != .always or
        inst.stepRetrig(row, step) >= 2 or
        inst.stepMicro(row, step) != 0;
    if (tuned and modified) return .{ '{', '}' };
    if (tuned) return .{ '(', ')' };
    if (modified) return .{ '<', '>' };
    return .{ '[', ']' };
}

pub fn StepRange(comptime T: type) type {
    return struct { lo: T, hi: T };
}

/// Selection between the visual/operator anchor and the current cursor
/// step, order-independent.
pub fn selectionRange(comptime T: type, anchor: ?T, cursor: T) StepRange(T) {
    const a = anchor orelse cursor;
    return .{ .lo = @min(a, cursor), .hi = @max(a, cursor) };
}

/// `selectionRange` for an axis whose cursor names a grid cell rather than a
/// raw step. A cell covers `stride` raw steps, so the range has to run to the
/// end of the cursor's cell: stopping at its first step would quietly drop the
/// rest of the cell, and a selection dragged to the right edge would leave the
/// pattern's tail steps behind. Same widening the arrangement editor does with
/// `r.hi +| arr_grid.ticks()`.
pub fn gridSelectionRange(comptime T: type, anchor: ?T, cursor: T, stride: usize, count: usize) StepRange(T) {
    const r = selectionRange(T, anchor, cursor);
    if (count == 0 or stride <= 1) return r;
    return .{ .lo = r.lo, .hi = @intCast(@min(count - 1, @as(usize, r.hi) + stride - 1)) };
}

pub fn cellCount(ticks: u32, stride: u32) u32 {
    return std.math.divCeil(u32, ticks, stride) catch unreachable;
}

/// The row half of a 2D grid selection - the other axis to `StepRange`.
pub const RowRange = struct {
    lo: usize,
    hi: usize,

    pub fn height(self: RowRange) usize {
        return self.hi - self.lo + 1;
    }
};

/// Rows store only note heads. A later onset on the same lane takes priority.
pub fn covering(row: anytype, tick: usize) ?u16 {
    if (tick >= row.len) return null;
    var start = tick;
    while (true) : (start -= 1) {
        if (row[start]) |note| return if (tick - start < note.duration_steps) @intCast(start) else null;
        if (start == 0) return null;
    }
}

/// A coarse cell can contain several finer onsets. Target its first head,
/// falling back to the sustained note when the cell has no attack.
pub fn cellNote(row: anytype, tick: u16, stride: u32) ?u16 {
    if (tick >= row.len) return null;
    const end = @min(row.len, tick + (stride - tick % stride));
    for (tick..end) |i| if (row[i] != null) return @intCast(i);
    return covering(row, tick);
}

pub fn resize(row: anytype, start: u16, length: i32) void {
    if (start >= row.len or row[start] == null) return;
    const end = @min(row.len, @as(usize, start) + @as(usize, @intCast(@max(length, 1))));
    var i: usize = @as(usize, start) + 1;
    while (i < end and row[i] == null) i += 1;
    row[start].?.duration_steps = @intCast(i - start);
}

pub fn nudgeLength(row: anytype, start: u16, delta: i32) void {
    resize(row, start, @as(i32, row[start].?.duration_steps) + delta);
}

/// A new attack splits a held note, without erasing any finer onsets.
pub fn drawNote(inst: anytype, lane: u8, tick: u16, stride: u32, vel: u8) void {
    if (lane >= inst.midi.len or tick >= inst.step_count) return;
    const row = inst.midi[lane];
    if (row[tick] != null) return;
    if (covering(row, tick)) |prev| row[prev].?.duration_steps = tick - prev;
    row[tick] = @TypeOf(inst.*).gridNote(lane, tick, vel);
    resize(row, tick, @intCast(stride));
}

pub fn fillRow(inst: anytype, lane: u8, stride: u32) void {
    const row = inst.midi[lane];
    @memset(row, null);
    var tick: u32 = 0;
    while (tick < row.len) : (tick += stride) {
        row[tick] = @TypeOf(inst.*).gridNote(lane, @intCast(tick), @TypeOf(inst.*).vel_full);
        row[tick].?.duration_steps = @intCast(@min(stride, row.len - tick));
    }
}

pub fn paint(inst: anytype, lane: u8, tick: u16, stride: u32, on: bool) void {
    if (on) {
        drawNote(inst, lane, tick, stride, @TypeOf(inst.*).vel_full);
    } else if (cellNote(inst.midi[lane], tick, stride)) |head| {
        inst.toggleStep(lane, head);
    }
}

pub fn beginStroke(app: anytype, inst: anytype, lane: u8, tick: u16, stride: u32, ev: anytype) ?bool {
    const head = cellNote(inst.midi[lane], tick, stride);
    if (ev.ctrl and ev.button != .right) {
        const start = head orelse tick;
        drawNote(inst, lane, start, stride, @TypeOf(inst.*).vel_full);
        app.grid_note_drag = .{ .lane = lane, .start = start };
        return null;
    }
    const on = ev.button != .right and (ev.shift or head == null);
    if (on and ev.shift and head != null)
        inst.setStepVel(lane, head.?, @TypeOf(inst.*).vel_full)
    else
        paint(inst, lane, tick, stride, on);
    return on;
}

/// Walk once across a visible row, carrying tails in from the left edge.
pub const Cell = struct {
    head: ?u16 = null,
    multiple: bool = false,

    pub fn advance(self: *Cell, row: anytype, start: u32, stride: u32) void {
        if (self.head) |h| {
            if (row[h] == null or @as(u32, h) + row[h].?.duration_steps <= start) self.head = null;
        }
        self.multiple = false;
        for (start..@min(start + stride, row.len)) |i| {
            if (row[i] == null) continue;
            if (self.head != null and self.head.? >= start) self.multiple = true;
            self.head = @intCast(i);
        }
    }

    pub fn glyph(self: Cell, row: anytype, start: u32) u8 {
        const head = self.head orelse return ' ';
        if (self.multiple) return '+';
        if (head < start) return '=';
        return velocityBand(row[head].?.velocity).glyph();
    }
};

pub const NoteDrag = struct {
    lane: u8,
    start: u16,
    /// Null for a length drag. Otherwise retain the grab offset in cells.
    move_offset: ?i32 = null,
    undo_pending: bool = false,

    pub fn update(self: *NoteDrag, inst: anytype, lane: u8, tick: u16, stride: u32) void {
        if (!inst.stepActive(self.lane, self.start)) return;
        const row = inst.midi[self.lane];
        const offset = self.move_offset orelse {
            resize(row, self.start, @as(i32, tick) + @as(i32, @intCast(stride)) - self.start);
            return;
        };
        const target = std.math.cast(u16, @as(i32, tick) - offset) orelse return;
        if (self.start == target and self.lane == lane) return;
        var note = row[self.start].?;
        const end = @as(usize, target) + note.duration_steps;
        if (end > inst.step_count) return;
        const dest = inst.midi[lane];
        // Never overwrite another note or shorten it while dragging past.
        if (covering(dest, target)) |head| {
            if (lane != self.lane or head != self.start) return;
        }
        for (target..end) |i| {
            if (dest[i] != null and (lane != self.lane or i != self.start)) return;
        }
        note.step = target;
        note.pitch = @intCast(lane);
        row[self.start] = null;
        dest[target] = note;
        self.lane = lane;
        self.start = target;
    }
};

pub const StepEdit = enum { length, velocity, tune, micro, retrig, probability, condition };

/// Apply one per-hit edit across active cells in a visual selection.
pub fn editRange(inst: anytype, rows: RowRange, range: anytype, edit: StepEdit, delta: i32) u32 {
    var changed: u32 = 0;
    var row = rows.lo;
    while (row <= rows.hi) : (row += 1) {
        var step = range.lo;
        while (step <= range.hi) : (step += 1) {
            const r: u8 = @intCast(row);
            const s: u16 = @intCast(step);
            if (!inst.stepActive(r, s)) continue;
            switch (edit) {
                .length => nudgeLength(inst.midi[r], s, delta),
                .velocity => inst.nudgeStepVel(r, s, delta),
                .tune => inst.nudgeStepTune(r, s, delta),
                .micro => inst.nudgeStepMicro(r, s, delta),
                .retrig => inst.cycleStepRetrig(r, s),
                .probability => inst.cycleStepProb(r, s),
                .condition => inst.cycleStepCond(r, s, delta),
            }
            changed += 1;
        }
    }
    return changed;
}

/// Vim's visual/visual-line split applied to a (row, step) grid: `V`
/// (linewise) leaves the row anchor null and selects every row, `v`
/// (blockwise) anchors it so the selection is the band between the anchor
/// and the cursor row. A "line" here is one full column of the grid at a
/// step, so linewise means every pad/slice/pitch - which is exactly what
/// visual mode used to do unconditionally, hence null being the wide case.
pub fn rowRange(comptime T: type, anchor: ?T, cursor: T, max_rows: usize) RowRange {
    const top = max_rows -| 1;
    const a = anchor orelse return .{ .lo = 0, .hi = top };
    const lo: usize = @min(@as(usize, a), @as(usize, cursor));
    const hi: usize = @max(@as(usize, a), @as(usize, cursor));
    return .{ .lo = @min(lo, top), .hi = @min(hi, top) };
}

/// Dot keeps the other corner relative to the cursor. Only a linewise
/// selection has no anchor at all.
pub fn rowOffset(anchor: anytype, cursor: usize) ?i32 {
    const row = anchor orelse return null;
    return @as(i32, @intCast(row)) - @as(i32, @intCast(cursor));
}

pub fn repeatRow(comptime T: type, offset: ?i32, cursor: usize, count: usize) ?T {
    var row: u16 = @intCast(cursor);
    moveClamped(&row, offset orelse return null, count);
    return @intCast(row);
}

/// Which row a range clipboard's first row pastes onto. A linewise yank
/// (every row) keeps its absolute rows - pasting a whole-grid copy must not
/// slide the pattern down just because the cursor sits on pad 3. A blockwise
/// yank pastes at the cursor row instead, vim's own blockwise-paste rule,
/// clamped so the block stays inside the grid.
pub fn pasteBaseRow(clip: anytype, cursor_row: usize, max_rows: usize) usize {
    const h = @as(usize, clip.row_hi) - @as(usize, clip.row_lo) + 1;
    if (clip.linewise or h >= max_rows) return 0;
    return @min(cursor_row, max_rows - h);
}

/// Move a cursor by `delta`, clamped to `[0, count-1]` (or 0 if `count`
/// is 0). Covers moveStep/movePad/moveSlice alike - they differ only in
/// which count they clamp against. `cursor` is `*u8` (Slicer) or `*u16`
/// (drum) - generic over the pointee's width.
pub fn moveClamped(cursor: anytype, delta: i32, count: usize) void {
    if (count == 0) {
        cursor.* = 0;
        return;
    }
    const top: i64 = @intCast(count - 1);
    const target = @as(i64, cursor.*) + delta;
    cursor.* = @intCast(std.math.clamp(target, 0, top));
}

/// Last raw step the grid can actually put a cursor on at `stride`: the start
/// of the final whole cell, not `count - 1`. A pattern is rarely a whole
/// number of cells at a coarse grid, and the leftover tail steps have no
/// column of their own to sit in.
pub fn lastGridStep(stride: usize, count: usize) usize {
    if (count == 0 or stride == 0) return 0;
    return (count - 1) / stride * stride;
}

/// Move a cursor by `delta` **grid cells** when the grid is coarser than the
/// pattern's storage. The cursor is stored in raw steps, so this converts to a
/// cell index, moves, clamps to the last whole cell, and converts back - which
/// snaps the cursor back onto the grid as a side effect.
///
/// `moveClamped` is wrong for this axis even with a pre-multiplied delta: it
/// clamps to `count - 1`, and whenever the pattern is not a whole number of
/// cells that lands the cursor between columns. Every later move then keeps
/// that offset, so hits get stamped on steps the grid never draws and the
/// cursor visibly desyncs from the highlighted column (running the cursor to
/// the right edge and back was the reproducer).
pub fn moveGridClamped(cursor: anytype, delta: i32, stride: usize, count: usize) void {
    if (count == 0 or stride == 0) {
        cursor.* = 0;
        return;
    }
    const s: i64 = @intCast(stride);
    const top_cell: i64 = @intCast((count - 1) / stride);
    const cell = @divFloor(@as(i64, cursor.*), s) + delta;
    cursor.* = @intCast(std.math.clamp(cell, 0, top_cell) * s);
}

/// Steps in one bar of the project's meter. `+`/`-` resize by this, matching
/// the piano roll's own bar-at-a-time loop resize - a step grid used to be one
/// fixed bar of 16, so resizing it by beats made sense; with storage at 32
/// ticks per beat the musical unit the rest of the app edits in is the bar.
pub fn barSteps(quarter_beats_per_bar: f64, steps_per_beat: u8) u16 {
    const n = quarter_beats_per_bar * @as(f64, @floatFromInt(@max(steps_per_beat, 1)));
    if (!(n >= 1.0)) return @max(steps_per_beat, 1); // also catches NaN
    return @intFromFloat(@min(n, @as(f64, std.math.maxInt(u16))));
}

/// Resize a step pattern by `count` whole `unit`s (a bar's worth of steps),
/// without narrowing count-prefix arithmetic before clamping to the pattern's
/// u16 storage range. Shrinking floors at one unit, so `-` can't leave a
/// pattern shorter than the bar the grid draws.
pub fn resizeByUnits(step_count: u16, unit: u16, count: i32, grow: bool) u16 {
    const u: u32 = @max(unit, 1);
    const current: u32 = step_count;
    const amount = u * @as(u32, @intCast(@max(count, 1)));
    return @intCast(if (grow)
        @min(@as(u32, std.math.maxInt(u16)), current + amount)
    else
        @max(u, current -| amount));
}

test "unit resize clamps large count prefixes and floors at one unit" {
    try std.testing.expectEqual(std.math.maxInt(u16), resizeByUnits(16, 128, 4096, true));
    try std.testing.expectEqual(@as(u16, 128), resizeByUnits(256, 128, 4096, false));
    // 4/4 at 32 ticks per beat is a 128-step bar; a meaningless meter falls
    // back to one beat rather than zero.
    try std.testing.expectEqual(@as(u16, 128), barSteps(4.0, 32));
    try std.testing.expectEqual(@as(u16, 32), barSteps(0.0, 32));
}

/// The arrangement stamps the same active pattern the grid edits. Brackets
/// wrap, while a counted gt picks a one-based slot like the pad panel.
pub fn changeVariant(app: anytype, track: usize, motion: enum { previous, next, jump }) void {
    if (track >= app.session.racks.items.len) return;
    switch (app.session.racks.items[track].instrument) {
        inline .drum_machine, .slicer => |*grid, kind| {
            if (grid.variant_count <= 1) {
                app.setStatus("one pattern - N creates another in the {s} grid", .{if (kind == .drum_machine) "drum" else "slicer"});
                return;
            }
            const count = app.pending_prefix_count;
            const delta: i32 = switch (motion) {
                .previous => -app.takeCount(),
                .next => app.takeCount(),
                .jump => if (count == 0) 1 else @as(i32, @intCast(@min(count, grid.variant_count))) - 1 - grid.variant,
            };
            if (@mod(delta, grid.variant_count) != 0) {
                if (kind == .drum_machine) history.recordDrum(app, @intCast(track)) else history.recordSlicer(app, @intCast(track));
                grid.cycleVariant(delta);
                if (kind == .drum_machine and app.drum_track == track)
                    clampToGrid(&app.drum_cursor[1], app.drum_grid.ticks(), grid.step_count);
                if (kind == .slicer and app.slicer_track == track)
                    clampToGrid(&app.slicer_cursor[1], app.slicer_grid.ticks(), grid.step_count);
            }
            app.setStatus("pattern {c} ({d}/{d})", .{
                DrumMachine.variantLetter(grid.variant), grid.variant + 1, grid.variant_count,
            });
        },
        else => app.setStatus("not a drum or slicer track", .{}),
    }
}

/// The next variant can inherit the deleted one's letter, so comparing
/// letters in syncLinkedStamp would write its hits into the old stamp.
pub fn detachDeletedVariant(app: anytype, track: u16) void {
    const link = app.stamp_link orelse return;
    if (link.track == track) app.stamp_link = null;
}

/// Copy the drum or slicer grid into the arrangement stamp it was opened on
/// (see `App.stamp_link`). Runs after key dispatch and on each tick for
/// edits from other sources. Drops the link once the grid moves to another
/// pattern or the stamp is gone.
pub fn syncLinkedStamp(app: anytype) void {
    const link = app.stamp_link orelse return;
    const track = switch (app.view) {
        .drum_grid => app.drum_track,
        .slicer_grid => app.slicer_track,
        else => return,
    };
    if (link.track != track) return;
    const lane = app.session.arrangement.lane(link.track) orelse {
        app.stamp_link = null;
        return;
    };
    const clip = lane.clipStartingAt(link.start_tick, link.layer) orelse {
        app.stamp_link = null;
        app.setStatus("stamp gone - editing the pattern now", .{});
        return;
    };
    if (std.meta.activeTag(clip.content) != .drum) {
        app.stamp_link = null;
        return;
    }
    const stamp = &clip.content.drum;
    switch (app.session.racks.items[link.track].instrument) {
        inline .drum_machine, .slicer => |*grid| {
            if (grid.variant != stamp.variant) {
                app.stamp_link = null;
                app.setStatus("left the stamp - editing pattern {c}", .{DrumMachine.variantLetter(grid.variant)});
                return;
            }
            if (stamp.step_count == grid.step_count and stamp.steps_per_beat == grid.steps_per_beat and midiEql(&stamp.midi, &grid.midi)) return;
            const fresh = DrumMachine.dupeMidi(app.allocator, &grid.midi) catch return;
            DrumMachine.freeMidi(app.allocator, &stamp.midi);
            stamp.midi = fresh;
            stamp.step_count = grid.step_count;
            stamp.steps_per_beat = grid.steps_per_beat;
        },
        else => {
            app.stamp_link = null;
            return;
        },
    }
    app.dirty = true;
    if (app.session.song_mode) app.session.rebuildSongData();
}

fn midiEql(a: *const [DrumMachine.max_pads][]?DrumMachine.MidiNote, b: *const [DrumMachine.max_pads][]?DrumMachine.MidiNote) bool {
    for (a, b) |row_a, row_b| {
        if (row_a.len != row_b.len) return false;
        for (row_a, row_b) |cell_a, cell_b| {
            if ((cell_a == null) != (cell_b == null)) return false;
            if (cell_a) |x| if (!std.meta.eql(x, cell_b.?)) return false;
        }
    }
    return true;
}

/// Pull a cursor back onto the grid and inside `count` - for wherever the
/// pattern shrank under it (resize, variant switch, undo). The old
/// `cursor = step_count - 1` idiom predates coarse grids and lands the cursor
/// between columns; see `moveGridClamped`.
pub fn clampToGrid(cursor: anytype, stride: usize, count: usize) void {
    const s = @max(stride, 1);
    cursor.* = @intCast(@min(@as(usize, cursor.*), lastGridStep(s, count)) / s * s);
}

const BarPosition = struct { current: i64, len: i64, top: i64 };

fn barPosition(cursor: anytype, step_count: anytype, bar_len: anytype) ?BarPosition {
    if (step_count == 0 or bar_len == 0) {
        cursor.* = 0;
        return null;
    }
    const len: i64 = @intCast(bar_len);
    return .{ .current = @divFloor(@as(i64, cursor.*), len), .len = len, .top = @as(i64, step_count) - 1 };
}

/// w/b: jump the step cursor `delta` groups forward/back, snapping to the
/// nearest group boundary first. Drum and slicer pass their live
/// `steps_per_beat`; piano and automation pass their own grid-derived width.
pub fn jumpBar(cursor: anytype, delta: i32, step_count: anytype, bar_len_arg: anytype) void {
    const pos = barPosition(cursor, step_count, bar_len_arg) orelse return;
    cursor.* = @intCast(std.math.clamp((pos.current + delta) * pos.len, 0, pos.top));
}

/// dw/yw's range end: the last step of the nth bar forward (inclusive),
/// not w's own landing step (see piano.zig's identical vim dw nuance).
pub fn operatorBarForward(cursor: anytype, n: i32, step_count: anytype, bar_len_arg: anytype) void {
    const pos = barPosition(cursor, step_count, bar_len_arg) orelse return;
    cursor.* = @intCast(std.math.clamp((pos.current + n) * pos.len - 1, 0, pos.top));
}

/// db/yb's range start: the first step of the nth bar back.
pub fn operatorBarBackward(cursor: anytype, n: i32, step_count: anytype, bar_len_arg: anytype) void {
    const pos = barPosition(cursor, step_count, bar_len_arg) orelse return;
    cursor.* = @intCast(std.math.clamp((pos.current - n + 1) * pos.len, 0, pos.top));
}

/// Step index at column `x` within a row, or null if `x` falls in the
/// gutter or past the last visible step. Replays the exact column math the
/// views' render loop uses (starting from `scroll`, then its separators and
/// cells) rather than deriving a closed form.
pub fn stepAt(comptime T: type, gutter: usize, cell_width: usize, scroll: u32, step_count: anytype, steps_per_beat: u8, stride: u32, x: usize) ?T {
    if (x < gutter) return null;
    var col = gutter;
    var s: u32 = scroll;
    while (s < step_count) : (s += @max(stride, 1)) {
        if (s % @max(steps_per_beat, 1) == 0) col += 1;
        if (x < col + cell_width) return if (x < col) null else @intCast(s); // `x < col`: landed on the separator itself
        col += cell_width;
    }
    return null;
}

test "stepAt follows beat separators at the live grid resolution" {
    try std.testing.expectEqual(@as(?u16, null), stepAt(u16, 10, 3, 0, 12, 3, 1, 10));
    try std.testing.expectEqual(@as(?u16, 0), stepAt(u16, 10, 3, 0, 12, 3, 1, 11));
    try std.testing.expectEqual(@as(?u16, 2), stepAt(u16, 10, 3, 0, 12, 3, 1, 17));
    try std.testing.expectEqual(@as(?u16, null), stepAt(u16, 10, 3, 0, 12, 3, 1, 20));
    try std.testing.expectEqual(@as(?u16, 3), stepAt(u16, 10, 3, 0, 12, 3, 1, 21));
}

/// Arms `op` ('d' or 'y') as a pending operator (see the operator-pending
/// block in each editor's `handleKey`): remembers the cursor as the range
/// anchor - same field visual mode's `v` sets, so the eventual delete/yank
/// reuses `selectionRange` as-is - and sets the status line. Shared body of
/// drum.zig's/slicer.zig's `armOperator`, which differ only in field names
/// and the row noun ("pad"/"slice") in the `d` status message.
/// `row_anchor` is cleared: the operator form (`d`/`y` + a motion) is
/// linewise, acting on every row across the range it covers - `v` first is
/// the route to a blockwise operator, exactly as in vim.
pub fn armOperator(app: anytype, anchor: anytype, row_anchor: anytype, cursor: anytype, op_pending: anytype, op: u8, row_noun: []const u8) void {
    anchor.* = cursor.*;
    row_anchor.* = null;
    op_pending.* = op;
    if (op == 'd')
        app.setStatus("d: h/l/H/L/g/G/w/b act on the range, dd clears the cursor {s}'s row", .{row_noun})
    else
        app.setStatus("y: h/l/H/L/g/G/w/b act on the range, yy yanks the whole pattern", .{});
}

/// Leave visual mode, clearing both anchors so the selection can't linger.
/// Shared body of drum.zig's/slicer.zig's `exitVisual`.
pub fn exitVisual(app: anytype, anchor: anytype, row_anchor: anytype) void {
    _ = app.modal.setMode(.normal);
    anchor.* = null;
    row_anchor.* = null;
}

/// `v`/`V`'s shared entry: arm a visual selection on the step axis, with the
/// row axis either anchored to the cursor row (`v`, blockwise) or left open
/// (`V`, linewise - every row). Shared body of the two editors' `v`/`V` arms.
pub fn enterVisual(app: anytype, anchor: anytype, row_anchor: anytype, cursor_step: anytype, cursor_row: anytype, blockwise: bool, row_noun: []const u8) void {
    anchor.* = cursor_step;
    row_anchor.* = if (blockwise) cursor_row else null;
    app.modal.mode = .visual;
    if (blockwise)
        app.setStatus("visual: h/l extend, j/k grow the {s} block, o corner, y/d/p, esc", .{row_noun})
    else
        app.setStatus("visual line: h/l extend (every {s}), o other end, y/d/p, esc", .{row_noun});
}

/// Force one step to a given active/velocity state via the public toggle +
/// velocity API (no direct bitmask poking, so this stays in step with
/// whatever the instrument does internally on toggle). `inst` is a
/// `*DrumMachine` or `*Slicer` - both duck-type the same step API.
pub fn setStep(inst: anytype, row: u8, step: anytype, active: bool, vel: u8) void {
    if (inst.stepActive(row, step) != active) inst.toggleStep(row, step);
    if (active) inst.setStepVel(row, step, vel);
}

/// Double a loop and copy its first half, preserving every MIDI-note field.
/// Returns false when the loop is already too long to double without
/// exceeding the instrument's own step ceiling (`max_steps` - each call
/// site passes its own instrument's constant, since Slicer's and the drum
/// machine's have diverged).
pub fn doublePattern(inst: anytype, max_rows: usize, max_steps: anytype) bool {
    const old_count = inst.step_count;
    if (old_count > @divTrunc(@as(@TypeOf(old_count), @intCast(max_steps)), 2)) return false;
    inst.setStepCount(old_count * 2);
    for (0..max_rows) |row| {
        var step: @TypeOf(old_count) = 0;
        while (step < old_count) : (step += 1) {
            const target = old_count + step;
            inst.midi[row][target] = inst.midi[row][step];
            if (inst.midi[row][target]) |*note| note.step = target;
        }
    }
    return true;
}

/// Clear the `rows` band's steps within `r`.
pub fn clearRange(inst: anytype, rows: RowRange, r: anytype) void {
    for (rows.lo..rows.hi + 1) |row| {
        var s = r.lo;
        while (s <= r.hi) : (s += 1) setStep(inst, @intCast(row), s, false, 0);
    }
}

/// Yank the `rows` band's steps within `r` into a heap-allocated `Clip`
/// whose `notes` fields are per-row slices sized to the range's actual width.
/// See `StepRangeClip`. Rows are stored at their absolute index; the band is
/// recorded separately from `linewise` since the slice count can change
/// between yank and paste (see `pasteBaseRow`). `r` may be any width; the
/// caller owns the result and must free it with `Clip.deinit`.
pub fn yankRangeDyn(comptime Clip: type, allocator: std.mem.Allocator, inst: anytype, rows: RowRange, r: anytype, linewise: bool) !Clip {
    const width: u32 = @as(u32, r.hi) - @as(u32, r.lo) + 1;
    var clip: Clip = .{
        .width = @intCast(width),
        .row_lo = @intCast(rows.lo),
        .row_hi = @intCast(rows.hi),
        .linewise = linewise,
        .notes = undefined,
    };
    // Only the selected band is allocated, so deinit must free exactly that
    // band - hence `row_lo`/`row_hi` living on the clip rather than being
    // recomputed. `row` walks absolute row indices, same as the caller's.
    var row: usize = rows.lo;
    errdefer for (rows.lo..row) |i| {
        allocator.free(clip.notes[i]);
    };
    while (row <= rows.hi) : (row += 1) {
        clip.notes[row] = try allocator.alloc(?@TypeOf(inst.*).MidiNote, width);
        var s = r.lo;
        while (s <= r.hi) : (s += 1) {
            const offset: u32 = @as(u32, s) - @as(u32, r.lo);
            clip.notes[row][offset] = inst.midi[row][s];
        }
    }
    return clip;
}

/// `pasteRange`'s counterpart for a dynamically-sized `clip` (see
/// `yankRangeDyn`/`StepRangeClip`).
pub fn pasteRangeDyn(inst: anytype, max_rows: usize, clip: anytype, base: anytype, base_row: usize, reps: u32) @TypeOf(base) {
    const T = @TypeOf(base);
    var i: T = 0;
    const width = @min(inst.step_count -| base, @as(u32, clip.width) * reps);
    while (i < width) : (i += 1) {
        const target = base + i;
        const idx: usize = i % clip.width;
        for (clip.row_lo..@as(usize, clip.row_hi) + 1) |row| {
            const dest = base_row + (row - clip.row_lo);
            if (dest >= max_rows) break;
            inst.midi[dest][target] = clip.notes[row][idx];
            if (inst.midi[dest][target]) |*note| {
                note.pitch = @intCast(dest);
                note.step = target;
            }
        }
    }
    return i;
}

test "cursor motions clamp maximum count prefixes without overflow" {
    var cursor: u8 = 7;
    moveClamped(&cursor, std.math.maxInt(i32), 16);
    try std.testing.expectEqual(@as(u8, 15), cursor);
    moveClamped(&cursor, std.math.minInt(i32), 16);
    try std.testing.expectEqual(@as(u8, 0), cursor);

    jumpBar(&cursor, std.math.maxInt(i32), 16, 4);
    try std.testing.expectEqual(@as(u8, 15), cursor);
    operatorBarForward(&cursor, std.math.maxInt(i32), 16, 4);
    try std.testing.expectEqual(@as(u8, 15), cursor);
    operatorBarBackward(&cursor, std.math.maxInt(i32), 16, 4);
    try std.testing.expectEqual(@as(u8, 0), cursor);
}

test "bar motions handle an empty grid" {
    var cursor: u8 = 12;
    jumpBar(&cursor, 1, 0, 4);
    try std.testing.expectEqual(@as(u8, 0), cursor);
    operatorBarForward(&cursor, 1, 0, 4);
    operatorBarBackward(&cursor, 1, 0, 4);
    try std.testing.expectEqual(@as(u8, 0), cursor);
}

test "bar motions handle a zero-length bar (dynamic piano bar_len edge case)" {
    var cursor: u16 = 12;
    jumpBar(&cursor, 1, 16, @as(u16, 0));
    try std.testing.expectEqual(@as(u16, 0), cursor);
}

test "cursor motions work at u16 width past the old u8 ceiling" {
    var cursor: u16 = 200;
    moveClamped(&cursor, 100, 1000);
    try std.testing.expectEqual(@as(u16, 300), cursor);
    jumpBar(&cursor, 1, 1000, 4);
    try std.testing.expectEqual(@as(u16, 304), cursor);
    moveClamped(&cursor, std.math.maxInt(i32), 1000);
    try std.testing.expectEqual(@as(u16, 999), cursor);
}
