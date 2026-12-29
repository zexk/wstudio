//! Slicer-grid input: slice/step cursor, step + velocity edits, swing,
//! chop refinement (split/merge, boundary nudges), insert-mode qwerty
//! triggering, yank/paste, visual-mode range select, and operator+motion
//! grammar - the same editing surface the drum grid gives its pads
//! (editors/drum.zig), on top of the chop-specific gestures. The render
//! half lives in views/slicer.zig; the machine itself in dsp/slicer.zig.

const std = @import("std");
const ws = @import("wstudio");
const modal_mod = ws.input;
const Slicer = ws.dsp.Slicer;
const app_mod = @import("../app.zig");
const App = app_mod.App;
const StepRangeClip = app_mod.StepRangeClip;
const history = @import("../history.zig");
const commands_load = @import("../commands/load.zig");
const commands = @import("../commands.zig");
const step_grid = @import("step_grid.zig");

/// Grid geometry shared with the TUI render half (views/slicer.zig): the
/// mouse hit-testing below and the draw path must agree on every column and
/// row, so the layout math lives here once.
/// Left gutter before the step columns (matches views/drum.zig's shape).
pub const gutter: usize = 10;

/// The title and bar ruler precede the slice rows. The overview goes below.
pub const grid_top: usize = 2;

/// Rows the bank window occupies - a fixed 8-slice page, padded when the
/// last bank is partial so the grid height never jumps between banks.
pub fn bankRows(slice_count: u8) usize {
    return if (slice_count == 0) 0 else step_grid.rows_per_bank;
}

pub fn handleKey(app: *App, key: modal_mod.Key) bool {
    const slice = &app.slicer_cursor[0];
    const step = &app.slicer_cursor[1];
    const sl = app.slicerInst();

    if (app.modal.mode == .visual) return handleVisual(app, key);

    // Operator-pending: d/y + time motion, shared grammar
    // (docs/editing-grammar.md). Line tier is per-slice: dd clears just the
    // cursor slice's row (same as X); yy yanks the whole pattern as a
    // full-width range.
    if (app.slicer_op_pending) |op| {
        app.slicer_op_pending = null;
        switch (key) {
            // zig fmt: off
            .escape => { app.slicer_visual_anchor = null; app.setStatus("cancelled", .{}); return true; },
            .char => |c| switch (c) {
                '0' => {
                    if (app.modal.count > 0) { app.slicer_op_pending = op; return false; }
                    step.* = 0;
                    finishOperator(app, op);
                    return true;
                },
                '1'...'9' => { app.slicer_op_pending = op; return false; },
                'd', 'y' => {
                    if (c == op) {
                        if (op == 'd') clearSliceRow(app) else yankWholePattern(app);
                    } else app.setStatus("cancelled", .{});
                    return true;
                },
                'h' => { moveStep(app, -app.takeCount()); finishOperator(app, op); return true; },
                'l' => { moveStep(app, app.takeCount()); finishOperator(app, op); return true; },
                'H' => { moveStep(app, -4 * app.takeCount()); finishOperator(app, op); return true; },
                'L' => { moveStep(app, 4 * app.takeCount()); finishOperator(app, op); return true; },
                'g' => { step.* = 0; finishOperator(app, op); return true; },
                'G' => {
                    step.* = @intCast(step_grid.lastGridStep(app.slicer_grid.ticks(), sl.step_count));
                    finishOperator(app, op);
                    return true;
                },
                'w' => { operatorBarForward(app, app.takeCount()); finishOperator(app, op); return true; },
                'b' => { operatorBarBackward(app, app.takeCount()); finishOperator(app, op); return true; },
                else => { app.slicer_visual_anchor = null; app.setStatus("cancelled", .{}); return true; },
            },
            else => { app.slicer_visual_anchor = null; app.setStatus("cancelled", .{}); return true; },
        }
    }

    // Multi-key prefixes (docs/editing-grammar.md): `c`, `g`, and `z` armed below
    // drain on the next key (gg = pattern start, gG = last step, zg = finer
    // grid, zG = coarser). An unknown pair falls through, so a prefix never
    // eats a key it doesn't own.
    if (app.takePrefix(key)) |p| switch (p) {
        'c' => switch (key.char) {
            'v' => { cycleStepVelocity(app); return true; },
            'r' => { cycleStepRetrig(app); return true; },
            else => {},
        },
        'g' => switch (key.char) {
            '[', ']' => {
                const hit = cursorHit(app) orelse return true;
                app.modal.count = app.pending_prefix_count;
                const delta = @as(i32, @intCast(app.slicer_grid.ticks())) * app.takeCount();
                step_grid.nudgeLength(hit.sl.midi[hit.slice], hit.step, if (key.char == '[') -delta else delta);
                return true;
            },
            'g' => { step.* = 0; return true; },
            't' => {
                const count = app.pending_prefix_count;
                cycleVariant(app, if (count == 0) 1 else @as(i32, @intCast(@min(count, sl.variant_count))) - 1 - sl.variant);
                return true;
            },
            'N' => { addBlankVariant(app); return true; },
            'G' => { step.* = @intCast(step_grid.lastGridStep(app.slicer_grid.ticks(), sl.step_count)); return true; },
            else => {},
        },
        'z' => switch (key.char) {
            'g' => { zoom(app, 1); return true; },
            'G' => { zoom(app, -1); return true; },
            else => {},
        },
        else => {},
    };

    switch (key) {
        .escape => { app.view = .tracks; return true; },
        // Enter toggles a step. Empty machines load audio; loaded clips must
        // be chopped before a slice row can hold steps.
        .enter => {
            if (sl.slice_count == 0) {
                if (!sl.hasAudio()) commands_load.cmdLoad(app, "") else app.setStatus("no slices  q chop or :slice <n>", .{});
                return true;
            }
            history.recordSlicer(app, app.slicer_track);
            if (sl.stepActive(@intCast(slice.*), step.*))
                sl.toggleStep(@intCast(slice.*), step.*)
            else
                step_grid.drawNote(sl, @intCast(slice.*), step.*, app.slicer_grid.ticks(), Slicer.vel_full);
            return true;
        },
        .ctrl_r => { history.doRedo(app); return true; },
        // zig fmt: on
        .char => |c| {
            switch (c) {
                // 'i' falls through to modal.handle: insert mode then owns
                // every key as qwerty slice triggers (see recordNote).
                'h' => moveStep(app, -app.takeCount()),
                'l' => moveStep(app, app.takeCount()),
                'H' => moveStep(app, -4 * app.takeCount()),
                'L' => moveStep(app, 4 * app.takeCount()),
                'j' => moveSlice(app, app.takeCount()),
                'k' => moveSlice(app, -app.takeCount()),
                // J/K jump a whole bank of 8 slices - same MPC-style paging
                // as the drum grid's pads.
                'J' => moveSlice(app, 8 * app.takeCount()),
                'K' => moveSlice(app, -8 * app.takeCount()),
                '0' => {
                    if (app.modal.count > 0) return false;
                    step.* = 0;
                },
                // g/G are a two-key pair (gg = pattern start, gG = last
                // step): 'g' arms the prefix, the follow-up key drains it
                // above.
                'g' => {
                    _ = app.armPrefix('g');
                },
                // zig fmt: off
                // zig fmt: on
                'n' => stepEnter(app),
                'w' => jumpBar(app, app.takeCount()),
                'b' => jumpBar(app, -app.takeCount()),
                'a' => {
                    _ = app.session.engine.send(.{ .note_on = .{
                        .track = app.slicer_track,
                        .note = @intCast(slice.*),
                        .velocity = 0.9,
                    } });
                    app.setStatus("preview: slice {d}", .{slice.* + 1});
                },
                // Resizing by bars keeps the duration independent of grid zoom.
                '-' => {
                    history.recordSlicer(app, app.slicer_track);
                    sl.setStepCount(step_grid.resizeByUnits(sl.step_count, step_grid.barSteps(app.session.project.quarterBeatsPerBar(), sl.steps_per_beat), app.takeCount(), false));
                    step_grid.clampToGrid(step, app.slicer_grid.ticks(), sl.step_count);
                },
                '+' => {
                    history.recordSlicer(app, app.slicer_track);
                    sl.setStepCount(step_grid.resizeByUnits(sl.step_count, step_grid.barSteps(app.session.project.quarterBeatsPerBar(), sl.steps_per_beat), app.takeCount(), true));
                },
                'E' => doublePattern(app),
                'O' => sequenceSourceOrder(app),
                'B' => commands.run(app, "bpm-sync"),
                'q' => commands.run(app, "chop"),
                'Q' => commands.run(app, "chop-random"),
                'A' => {
                    if (!hasCursorSlice(app)) return true;
                    history.recordSlicer(app, app.slicer_track);
                    const mode = sl.cycleModeAll();
                    app.dirty = true;
                    app.setStatus("all slices: {s}", .{ws.dsp.pad.play_mode_names[@intFromEnum(mode)]});
                },
                // Chop refinement: split the cursor slice in half / merge it
                // into the one after it - the interactive loop that turns a
                // rough :chop into the chops you actually wanted.
                's' => {
                    // Preconditions checked here so a refused split doesn't
                    // push a no-op undo entry (the capture must predate the
                    // edit, so success can't be tested first).
                    if (slice.* >= sl.slice_count) {
                        app.setStatus("nothing to split", .{});
                    } else if (sl.slice_count >= Slicer.max_slices) {
                        app.setStatus("slice limit reached ({d})", .{Slicer.max_slices});
                    } else {
                        history.recordSlicerLayout(app, app.slicer_track);
                        _ = sl.splitSlice(@intCast(slice.*));
                        app.setStatus("split slice {d} - now {d} slices", .{ slice.* + 1, sl.slice_count });
                    }
                },
                'm' => {
                    if (slice.* + 1 >= sl.slice_count) {
                        app.setStatus("no slice to the right to merge", .{});
                    } else {
                        history.recordSlicerLayout(app, app.slicer_track);
                        _ = sl.mergeSliceRight(@intCast(slice.*));
                        app.setStatus("merged into slice {d} - now {d} slices", .{ slice.* + 1, sl.slice_count });
                    }
                },
                // Per-slice boundary/reverse nudges, routed over the command
                // queue like every other instrument param (undo coalesces a
                // run on the same boundary) - the grid's region percentages
                // track them live, the slice panel's waveform shows the chop
                // itself. Deeper per-slice params (pitch/ADSR/gain/pan) live
                // in that same slice editor on 'e'.
                'r' => nudgeSliceParam(app, 9, 1),
                // zig fmt: off
                '(' => nudgeSliceParam(app, 0, -app.takeCount()),
                ')' => nudgeSliceParam(app, 0, app.takeCount()),
                '{' => nudgeSliceParam(app, 1, -app.takeCount()),
                '}' => nudgeSliceParam(app, 1, app.takeCount()),
                '<' => adjustSwing(app, -1.0),
                '>' => adjustSwing(app, 1.0),
                // zig fmt: on
                'c' => {
                    _ = app.armPrefix('c');
                },
                '_' => nudgeVel(app, -app.takeCount()),
                '=' => nudgeVel(app, app.takeCount()),
                // The per-step parameter locks the note storage carries, on
                // the drum grid's own keys wherever the slicer hasn't already
                // spent them (its chop gestures came first): %/& are the two
                // halves of a trig condition (chance and rule, ANDed), ! flips
                // the machine-wide fill switch the FILL rules read, ;/' drag
                // one hit early or late, cr packs the step into a roll, and t/T
                // detune just this hit. The drum grid reaches cond on T, roll
                // on r and tune on (/), all of which mean something else here.
                '%' => cycleStepProb(app),
                '&' => cycleStepCond(app, app.takeCount()),
                '!' => {
                    const on = sl.toggleFill();
                    app.setStatus("fill {s}", .{if (on) "ON" else "off"});
                },
                ';' => nudgeMicro(app, -app.takeCount()),
                '\'' => nudgeMicro(app, app.takeCount()),
                'R' => startRenamePrompt(app),
                't' => nudgeTune(app, -app.takeCount()),
                'T' => nudgeTune(app, app.takeCount()),
                // z/Z: grid zoom as a two-key pair (zg = finer, zG =
                // coarser) - the same arms as the drum grid, with the same
                // preserve-the-timing resize.
                'z' => {
                    _ = app.armPrefix('z');
                },
                // $: this slice's own loop length, set where the cursor sits
                // instead of the drum grid's m/M nudges (m merges slices
                // here) - vim's "end of line", and pressing it on the length
                // it already has puts the row back on the pattern.
                '$' => setSliceLoop(app),
                // v: blockwise - a (slice, step) rectangle, one slice tall
                // until j/k grow it. V: linewise - the step range across
                // every slice (visual mode's old unconditional behaviour).
                // See step_grid.rowRange.
                'v' => if (hasCursorSlice(app)) step_grid.enterVisual(app, &app.slicer_visual_anchor, &app.slicer_visual_slice_anchor, step.*, @as(u8, @intCast(slice.*)), true, "slice"),
                'V' => if (hasCursorSlice(app)) step_grid.enterVisual(app, &app.slicer_visual_anchor, &app.slicer_visual_slice_anchor, step.*, @as(u8, @intCast(slice.*)), false, "slice"),
                'x' => clearCursorStep(app),
                'd' => if (hasCursorSlice(app)) armOperator(app, 'd'),
                'y' => if (hasCursorSlice(app)) armOperator(app, 'y'),
                'X' => {
                    if (!hasCursorSlice(app)) return true;
                    history.recordSlicer(app, app.slicer_track);
                    sl.clearSlice(@intCast(slice.*));
                },
                'F' => {
                    if (!hasCursorSlice(app)) return true;
                    history.recordSlicer(app, app.slicer_track);
                    step_grid.fillRow(sl, @intCast(slice.*), app.slicer_grid.ticks());
                },
                'u' => history.doUndo(app),
                'U' => history.doRedo(app),
                'p', 'P' => if (hasCursorSlice(app)) pasteSelection(app, @intCast(app.takeCount())),
                '.' => if (hasCursorSlice(app)) repeatLastEdit(app),
                // [/] cycle the pattern variant - the same pair as the drum
                // grid; ( ) nudge the slice start instead (see above).
                '[' => cycleVariant(app, -app.takeCount()),
                ']' => cycleVariant(app, app.takeCount()),
                'N' => {
                    if (sl.variant_count < Slicer.max_variants)
                        history.recordSlicer(app, app.slicer_track);
                    if (sl.addVariant())
                        app.setStatus("new pattern {c} (copy of previous)", .{Slicer.variantLetter(sl.variant)})
                    else
                        app.setStatus("pattern bank full ({d} max)", .{Slicer.max_variants});
                },
                'D' => {
                    if (sl.variant_count > 1)
                        history.recordSlicer(app, app.slicer_track);
                    if (sl.removeVariant()) {
                        step_grid.detachDeletedVariant(app, app.slicer_track);
                        step_grid.clampToGrid(step, app.slicer_grid.ticks(), sl.step_count);
                        app.setStatus("deleted pattern - now on {c}", .{Slicer.variantLetter(sl.variant)});
                    } else app.setStatus("can't delete the only pattern", .{});
                },
                'C' => {
                    if (!hasCursorSlice(app)) return true;
                    sl.cycleChokeGroup(@intCast(slice.*));
                    app.dirty = true;
                    const g = sl.choke_group[slice.*];
                    if (g == 0)
                        app.setStatus("choke group: none (overlap allowed)", .{})
                    else
                        app.setStatus("choke group: {d} (cuts group-mates)", .{g});
                },
                'e' => {
                    history.flushParamNudge(app);
                    app.sampler_target = .{ .slice = app.slicer_track };
                    app.sampler_param = 0;
                    app.sampler_return = .slicer_grid;
                    app.view = .sampler_editor;
                    return true;
                },
                else => return false,
            }
            return true;
        },
        else => return false,
    }
}

fn cycleStepVelocity(app: *App) void {
    const hit = cursorHit(app) orelse return;
    hit.sl.cycleStepVel(hit.slice, hit.step);
    app.setStatus("vel {d}", .{hit.sl.stepVel(hit.slice, hit.step)});
}

fn startRenamePrompt(app: *App) void {
    app.modal.mode = .command;
    app.cmd_history_pos = app.cmd_history.items.len;
    const text = std.fmt.bufPrint(&app.modal.cmd_buf, "rename ", .{}) catch return;
    app.modal.cmd_len = text.len;
    app.modal.cmd_cursor = text.len;
}

/// Nudge one of the cursor slice's params over the command queue, noting it
/// for coalesced undo - same route editors/sampler.zig's adjustParam takes.
fn nudgeSliceParam(app: *App, param: u8, steps: i32) void {
    const sl = app.slicerInst();
    const slice: u8 = @intCast(app.slicer_cursor[0]);
    if (slice >= sl.slice_count) return;
    app.dirty = true;
    const id = Slicer.paramId(slice, param);
    history.noteParamNudge(app, app.slicer_track, id, steps);
    _ = app.session.engine.send(.{ .set_track_param = .{ .track = app.slicer_track, .id = id, .steps = steps } });
}

/// Nudge the cursor step's velocity (full 1-127 range; 'cv' cycles the
/// named presets).
fn nudgeVel(app: *App, delta: i32) void {
    const hit = cursorHit(app) orelse return;
    hit.sl.nudgeStepVel(hit.slice, hit.step, delta);
    app.setStatus("vel {d}", .{hit.sl.stepVel(hit.slice, hit.step)});
}

/// Capture undo for the cursor hit, or report an empty step.
fn cursorHit(app: *App) ?struct { sl: *Slicer, slice: u8, step: u16 } {
    const sl = app.slicerInst();
    const slice: u8 = @intCast(app.slicer_cursor[0]);
    const step = step_grid.cellNote(sl.midi[slice], app.slicer_cursor[1], app.slicer_grid.ticks()) orelse {
        app.setStatus("no step here - enter places one", .{});
        return null;
    };
    history.recordSlicer(app, app.slicer_track);
    return .{ .sl = sl, .slice = slice, .step = step };
}

/// `t`/`T`: detune just the hit under the cursor, on top of the slice's own
/// pitch - Elektron's pitch parameter lock, the cheap slice of p-locks that
/// turns one chop into a melody.
fn nudgeTune(app: *App, delta: i32) void {
    const hit = cursorHit(app) orelse return;
    hit.sl.nudgeStepTune(hit.slice, hit.step, delta);
    app.dirty = true;
    const semis = hit.sl.stepTune(hit.slice, hit.step);
    app.setStatus("tune {s}{d} st", .{ if (semis > 0) "+" else "", semis });
}

/// `;`/`'`: shift the hit under the cursor early or late, in percent of a
/// step (±50, half a step either way).
fn nudgeMicro(app: *App, delta: i32) void {
    const hit = cursorHit(app) orelse return;
    hit.sl.nudgeStepMicro(hit.slice, hit.step, delta);
    app.dirty = true;
    const pct = hit.sl.stepMicro(hit.slice, hit.step);
    app.setStatus("micro {s}{d}%", .{ if (pct > 0) "+" else "", pct });
}

/// `R`: step the hit under the cursor through the roll sizes - a stutter on
/// one chop without programming it by hand.
fn cycleStepRetrig(app: *App) void {
    const hit = cursorHit(app) orelse return;
    hit.sl.cycleStepRetrig(hit.slice, hit.step);
    app.dirty = true;
    const n = hit.sl.stepRetrig(hit.slice, hit.step);
    if (n < 2) app.setStatus("roll off", .{}) else app.setStatus("roll x{d}", .{n});
}

/// `%`: step the hit under the cursor through the fire-chance presets.
fn cycleStepProb(app: *App) void {
    const hit = cursorHit(app) orelse return;
    hit.sl.cycleStepProb(hit.slice, hit.step);
    app.dirty = true;
    app.setStatus("chance {d}%", .{hit.sl.stepProb(hit.slice, hit.step)});
}

/// `&`: walk the hit's trig condition (1ST, FILL, the A:B ratios).
fn cycleStepCond(app: *App, delta: i32) void {
    const hit = cursorHit(app) orelse return;
    hit.sl.cycleStepCond(hit.slice, hit.step, delta);
    app.dirty = true;
    app.setStatus("cond {s}", .{hit.sl.stepCond(hit.slice, hit.step).label()});
}

/// `$`: loop the cursor slice over its first `cursor + 1` steps, so a 7-step
/// hat drifts against a 16-step kick (`DrumMachine.pad_len`'s m/M, aimed
/// instead of nudged). On the length it already has it goes back to the
/// pattern's own.
fn setSliceLoop(app: *App) void {
    if (!hasCursorSlice(app)) return;
    const sl = app.slicerInst();
    const slice: u8 = @intCast(app.slicer_cursor[0]);
    const len = app.slicer_cursor[1] + 1;
    history.recordSlicer(app, app.slicer_track);
    sl.setSliceLen(slice, if (sl.slice_len[slice] == len) 0 else len);
    app.dirty = true;
    if (sl.slice_len[slice] == 0)
        app.setStatus("slice {d}: follows the pattern ({d} steps)", .{ slice + 1, sl.step_count })
    else
        app.setStatus("slice {d}: loops over {d} of {d} steps", .{ slice + 1, sl.slice_len[slice], sl.step_count });
}

/// `z`/`Z`: change editing grid without touching stored hit positions.
fn zoom(app: *App, delta: i8) void {
    const next = if (delta > 0) app.slicer_grid.finer() else app.slicer_grid.coarser();
    if (next == app.slicer_grid) return;
    app.slicer_grid = next;
    // See drum.zig's zoom: a coarser grid can strand the cursor between
    // columns, so snap it onto the new cell.
    moveStep(app, 0);
    app.setStatus("grid: {s}", .{app.slicer_grid.label()});
}

/// Cycle the active pattern variant, keeping the step cursor inside the
/// new variant's step count - same shape as the drum grid's.
fn cycleVariant(app: *App, delta: i32) void {
    const sl = app.slicerInst();
    if (sl.variant_count <= 1) {
        app.setStatus("one pattern - N creates another", .{});
        return;
    }
    if (@rem(delta, sl.variant_count) != 0) {
        history.recordSlicer(app, app.slicer_track);
        sl.cycleVariant(delta);
    }
    step_grid.clampToGrid(&app.slicer_cursor[1], app.slicer_grid.ticks(), sl.step_count);
    app.setStatus("pattern {c} ({d}/{d})", .{
        Slicer.variantLetter(sl.variant), sl.variant + 1, sl.variant_count,
    });
}

/// Nudge the slicer's swing and echo the new value.
fn adjustSwing(app: *App, delta: f32) void {
    const sl = app.slicerInst();
    const before = sl.swing.load(.monotonic);
    sl.adjustSwing(delta);
    history.recordSwing(app, app.slicer_track, before);
    app.setStatus("swing {d:.0}%", .{sl.swing.load(.monotonic)});
}

/// Records a hit while the transport is rolling, quantized to the live step
/// (same insert-mode convention as `editors/drum.zig`'s `recordNote`).
pub fn recordNote(app: *App, pitch: u7, vel: u8) void {
    if (app.slicer_track >= app.session.racks.items.len) return;
    if (app.session.racks.items[app.slicer_track].instrument != .slicer) return;
    const snap = app.session.engine.uiSnapshot();
    if (!snap.playing or !app.recordingPositionAllowed(snap.position_frames)) return;
    const sl = app.slicerInst();
    if (sl.slice_count == 0) return;
    const slice: u8 = @intCast(pitch % sl.slice_count);
    const step = sl.currentStep();
    if (sl.stepActive(slice, step)) return;
    history.recordSlicer(app, app.slicer_track);
    step_grid.drawNote(sl, slice, step, app.slicer_grid.ticks(), vel);
    app.slicer_cursor = .{ slice, step };
    app.setStatus("rec: slice {d} step {d}", .{ slice + 1, step + 1 });
}

/// Move the step cursor by `delta` grid cells, clamped to the last whole cell
/// of the pattern - see step_grid.moveGridClamped on why the clamp has to be
/// grid-aware rather than `step_count - 1`.
fn moveStep(app: *App, delta: i32) void {
    step_grid.moveGridClamped(&app.slicer_cursor[1], delta, app.slicer_grid.ticks(), app.slicerInst().step_count);
}

/// Move the slice cursor by `delta` rows, clamped to the slice count.
fn moveSlice(app: *App, delta: i32) void {
    step_grid.moveClamped(&app.slicer_cursor[0], delta, app.slicerInst().slice_count);
}

fn stepEnter(app: *App) void {
    if (!hasCursorSlice(app)) return;
    const sl = app.slicerInst();
    const slice: u8 = @intCast(app.slicer_cursor[0]);
    const step = app.slicer_cursor[1];
    if (!sl.stepActive(slice, step)) {
        history.recordSlicer(app, app.slicer_track);
        step_grid.drawNote(sl, slice, step, app.slicer_grid.ticks(), Slicer.vel_full);
    }
    moveStep(app, app.takeCount());
}

fn hasCursorSlice(app: *App) bool {
    if (app.slicer_cursor[0] < app.slicerInst().slice_count) return true;
    app.setStatus("no slices  q chop or :slice <n>", .{});
    return false;
}

fn doublePattern(app: *App) void {
    const sl = app.slicerInst();
    if (sl.step_count > Slicer.max_steps / 2) {
        app.setStatus("can't double {d} steps ({d} max)", .{ sl.step_count, Slicer.max_steps });
        return;
    }
    history.recordSlicer(app, app.slicer_track);
    _ = step_grid.doublePattern(sl, Slicer.max_slices, Slicer.max_steps);
    app.setStatus("doubled loop to {d} cells", .{step_grid.cellCount(sl.step_count, app.slicer_grid.ticks())});
}

/// Rebuild the grid as the source-order staircase produced by conventional
/// slice-to-MIDI workflows: slice 1 on step 1, slice 2 on step 2, and so on.
fn sequenceSourceOrder(app: *App) void {
    const sl = app.slicerInst();
    if (sl.slice_count == 0) {
        app.setStatus("no slices to sequence", .{});
        return;
    }
    history.recordSlicer(app, app.slicer_track);
    // One slice per grid cell, not per storage step: a step used to be a
    // visible column, but storage now runs at 32 ticks per beat, so stepping
    // by 1 crammed the whole chop into the first fraction of a beat.
    const stride: u32 = @max(app.slicer_grid.ticks(), 1);
    const needed = @as(u32, sl.slice_count) * stride;
    sl.setStepCount(@intCast(@min(@max(@as(u32, sl.step_count), needed), @as(u32, Slicer.max_steps))));
    for (0..Slicer.max_slices) |row| sl.clearSlice(@intCast(row));
    for (0..sl.slice_count) |idx| {
        const at = @as(u32, @intCast(idx)) * stride;
        if (at >= sl.step_count) break;
        step_grid.drawNote(sl, @intCast(idx), @intCast(at), stride, Slicer.vel_full);
    }
    app.slicer_cursor = .{ 0, 0 };
    app.setStatus("sequenced {d} slices in source order", .{sl.slice_count});
}

/// w/b: jump the step cursor by beats.
fn jumpBar(app: *App, delta: i32) void {
    const sl = app.slicerInst();
    step_grid.jumpBar(&app.slicer_cursor[1], delta, sl.step_count, sl.steps_per_beat);
    moveStep(app, 0);
}

/// dw/yw's range end - see step_grid.operatorBarForward.
fn operatorBarForward(app: *App, n: i32) void {
    const sl = app.slicerInst();
    step_grid.operatorBarForward(&app.slicer_cursor[1], n, sl.step_count, sl.steps_per_beat);
    moveStep(app, 0);
}

/// db/yb's range start - see step_grid.operatorBarBackward.
fn operatorBarBackward(app: *App, n: i32) void {
    const sl = app.slicerInst();
    step_grid.operatorBarBackward(&app.slicer_cursor[1], n, sl.step_count, sl.steps_per_beat);
}

/// Arm `d`/`y` as a pending operator - see docs/editing-grammar.md.
fn armOperator(app: *App, op: u8) void {
    step_grid.armOperator(app, &app.slicer_visual_anchor, &app.slicer_visual_slice_anchor, &app.slicer_cursor[1], &app.slicer_op_pending, op, "slice");
}

/// Run the armed operator over anchor-to-cursor.
fn finishOperator(app: *App, op: u8) void {
    if (op == 'd') deleteSelection(app) else yankSelection(app);
}

/// `x`: clears just the (slice, step) under the cursor.
fn clearCursorStep(app: *App) void {
    const hit = cursorHit(app) orelse return;
    hit.sl.toggleStep(hit.slice, hit.step);
    app.setStatus("cleared step", .{});
}

/// `gN`: a new pattern of the same length with no hits, where `N` copies.
fn addBlankVariant(app: *App) void {
    const sl = app.slicerInst();
    if (sl.variant_count < Slicer.max_variants) history.recordSlicer(app, app.slicer_track);
    if (!sl.addVariant()) return app.setStatus("pattern bank full ({d} max)", .{Slicer.max_variants});
    _ = sl.clearGrid();
    app.setStatus("new pattern {c} (blank)", .{Slicer.variantLetter(sl.variant)});
}

/// `dd`: clear every step on the cursor slice's row (same clear as X).
fn clearSliceRow(app: *App) void {
    history.recordSlicer(app, app.slicer_track);
    app.slicerInst().clearSlice(@intCast(app.slicer_cursor[0]));
    app.setStatus("cleared slice {d}'s row", .{@as(u32, app.slicer_cursor[0]) + 1});
}

/// `yy` yanks all active rows as a full-width range.
fn yankWholePattern(app: *App) void {
    const sl = app.slicerInst();
    const save_cursor = app.slicer_cursor[1];
    app.slicer_visual_anchor = 0;
    app.slicer_cursor[1] = sl.step_count -| 1;
    yankSelection(app);
    app.slicer_cursor[1] = save_cursor;
    app.setStatus("yanked the whole pattern ({d} cells)", .{step_grid.cellCount(sl.step_count, app.slicer_grid.ticks())});
}

/// Visual mode's reduced key set - same shape as the drum grid's.
fn handleVisual(app: *App, key: modal_mod.Key) bool {
    if (app.slicer_visual_edit) return handleVisualEdit(app, key);
    switch (key) {
        // zig fmt: off
        .escape => { exitVisual(app); app.setStatus("selection cancelled", .{}); return true; },
        .enter => { app.slicer_visual_edit = true; app.setStatus("editing hits: hjkl/HJKL move, [] length, r reverse, i invert; _= velocity, tT tune, ;' timing, R roll, % chance, & condition", .{}); return true; },
        .char => |c| switch (c) {
            'h' => { moveStep(app, -app.takeCount()); return true; },
            'l' => { moveStep(app, app.takeCount()); return true; },
            'H' => { moveStep(app, -4 * app.takeCount()); return true; },
            'L' => { moveStep(app, 4 * app.takeCount()); return true; },
            'j' => { moveSlice(app, app.takeCount()); return true; },
            'k' => { moveSlice(app, -app.takeCount()); return true; },
            'J' => { moveSlice(app, 8 * app.takeCount()); return true; },
            'K' => { moveSlice(app, -8 * app.takeCount()); return true; },
            'w' => { jumpBar(app, app.takeCount()); return true; },
            'b' => { jumpBar(app, -app.takeCount()); return true; },
            'g' => { app.slicer_cursor[1] = 0; return true; },
            '0' => {
                if (app.modal.count > 0) return false;
                app.slicer_cursor[1] = 0;
                return true;
            },
            'G' => {
                const sl = app.slicerInst();
                app.slicer_cursor[1] = @intCast(step_grid.lastGridStep(app.slicer_grid.ticks(), sl.step_count));
                return true;
            },
            // vim's `o`: bounce the cursor to the selection's other corner
            // (see the drum grid's identical arm).
            'o' => {
                if (app.slicer_visual_anchor) |a| {
                    app.slicer_visual_anchor = app.slicer_cursor[1];
                    app.slicer_cursor[1] = a;
                }
                if (app.slicer_visual_slice_anchor) |a| {
                    app.slicer_visual_slice_anchor = @intCast(app.slicer_cursor[0]);
                    app.slicer_cursor[0] = a;
                }
                return true;
            },
            'y' => { yankSelection(app); return true; },
            'd' => { deleteSelection(app); return true; },
            'p', 'P' => { pasteSelection(app, @intCast(app.takeCount())); return true; },
            // zig fmt: on
            '1'...'9' => return false,
            else => return true,
        },
        else => return true,
    }
}

fn handleVisualEdit(app: *App, key: modal_mod.Key) bool {
    switch (key) {
        .escape, .enter => {
            app.slicer_visual_edit = false;
            app.setStatus("visual selection", .{});
        },
        .char => |c| switch (c) {
            'h' => transformSelection(app, .shift, 0, -@as(i32, @intCast(app.slicer_grid.ticks())) * app.takeCount()),
            'l' => transformSelection(app, .shift, 0, @as(i32, @intCast(app.slicer_grid.ticks())) * app.takeCount()),
            'H' => transformSelection(app, .shift, 0, -4 * @as(i32, @intCast(app.slicer_grid.ticks())) * app.takeCount()),
            'L' => transformSelection(app, .shift, 0, 4 * @as(i32, @intCast(app.slicer_grid.ticks())) * app.takeCount()),
            'j' => transformSelection(app, .shift, app.takeCount(), 0),
            'k' => transformSelection(app, .shift, -app.takeCount(), 0),
            'J' => transformSelection(app, .shift, 8 * app.takeCount(), 0),
            'K' => transformSelection(app, .shift, -8 * app.takeCount(), 0),
            '_' => editSelection(app, .velocity, -app.takeCount()),
            '=' => editSelection(app, .velocity, app.takeCount()),
            't' => editSelection(app, .tune, -app.takeCount()),
            'T' => editSelection(app, .tune, app.takeCount()),
            ';' => editSelection(app, .micro, -app.takeCount()),
            '\'' => editSelection(app, .micro, app.takeCount()),
            '[' => editSelection(app, .length, -@as(i32, @intCast(app.slicer_grid.ticks())) * app.takeCount()),
            ']' => editSelection(app, .length, @as(i32, @intCast(app.slicer_grid.ticks())) * app.takeCount()),
            'r' => transformSelection(app, .reverse, 0, 0),
            'i' => transformSelection(app, .invert, 0, 0),
            'R' => editSelection(app, .retrig, 1),
            '%' => editSelection(app, .probability, 1),
            '&' => editSelection(app, .condition, app.takeCount()),
            '0'...'9' => return false,
            else => {},
        },
        else => {},
    }
    return true;
}

const SelectionTransform = enum { shift, reverse, invert };

fn transformSelection(app: *App, transform: SelectionTransform, drow: i32, dstep: i32) void {
    const sl = app.slicerInst();
    const range = step_grid.gridSelectionRange(u16, app.slicer_visual_anchor, app.slicer_cursor[1], app.slicer_grid.ticks(), sl.step_count);
    const rows = sliceRange(app);
    var entry = history.captureSlicer(app, app.slicer_track);
    const changed = switch (transform) {
        .shift => sl.shiftRange(@intCast(rows.lo), @intCast(rows.hi), range.lo, range.hi, drow, dstep) orelse {
            if (entry) |*e| e.deinit(app.allocator);
            app.setStatus("can't move - selection would leave the grid", .{});
            return;
        },
        .reverse => sl.reverseRange(@intCast(rows.lo), @intCast(rows.hi), range.lo, range.hi),
        .invert => sl.invertRange(@intCast(rows.lo), @intCast(rows.hi), range.lo, range.hi),
    };
    if (changed == 0) {
        if (entry) |*e| e.deinit(app.allocator);
        app.setStatus("no hits selected", .{});
        return;
    }
    history.push(app, entry);
    if (transform == .shift) {
        step_grid.moveClamped(&app.slicer_cursor[0], drow, sl.slice_count);
        if (app.slicer_visual_slice_anchor) |*a| step_grid.moveClamped(a, drow, sl.slice_count);
        step_grid.moveClamped(&app.slicer_cursor[1], dstep, sl.step_count);
        if (app.slicer_visual_anchor) |*a| step_grid.moveClamped(a, dstep, sl.step_count);
    }
    app.setStatus("edited {d} selected hit{s}", .{ changed, if (changed == 1) "" else "s" });
}

fn editSelection(app: *App, edit: step_grid.StepEdit, delta: i32) void {
    const sl = app.slicerInst();
    const range = step_grid.gridSelectionRange(u16, app.slicer_visual_anchor, app.slicer_cursor[1], app.slicer_grid.ticks(), sl.step_count);
    var entry = history.captureSlicer(app, app.slicer_track);
    const changed = step_grid.editRange(sl, sliceRange(app), range, edit, delta);
    if (changed == 0) {
        if (entry) |*e| e.deinit(app.allocator);
    } else {
        history.push(app, entry);
    }
    app.setStatus("edited {d} selected hit{s}", .{ changed, if (changed == 1) "" else "s" });
}

fn exitVisual(app: *App) void {
    step_grid.exitVisual(app, &app.slicer_visual_anchor, &app.slicer_visual_slice_anchor);
    app.slicer_visual_edit = false;
}

/// The slice band the selection covers: the anchor-to-cursor block under
/// `v`, every slice under `V` (a null anchor) - and every slice for the
/// operator forms too, which never set one.
fn sliceRange(app: *App) step_grid.RowRange {
    return step_grid.rowRange(u8, app.slicer_visual_slice_anchor, @intCast(app.slicer_cursor[0]), app.slicerInst().slice_count);
}

/// Yank the selected slice band's steps within the selected range into the
/// range clipboard, rebased so the range's first step is bit 0. No width cap
/// - the clipboard is heap-allocated to fit the range (see `StepRangeClip`).
fn yankSelection(app: *App) void {
    const sl = app.slicerInst();
    const r = step_grid.gridSelectionRange(u16, app.slicer_visual_anchor, app.slicer_cursor[1], app.slicer_grid.ticks(), sl.step_count);
    const rows = sliceRange(app);
    const clip = step_grid.yankRangeDyn(StepRangeClip, app.allocator, sl, rows, r, app.slicer_visual_slice_anchor == null) catch {
        app.setStatus("yank failed - out of memory", .{});
        exitVisual(app);
        return;
    };
    if (app.slicer_range_clip) |*old| old.deinit(app.allocator);
    app.slicer_range_clip = clip;
    app.setStatus("yanked {d} cells x {d} slice(s)", .{ step_grid.cellCount(clip.width, app.slicer_grid.ticks()), rows.height() });
    exitVisual(app);
}

/// Clear the selected slice band's steps within the selected range.
fn deleteSelection(app: *App) void {
    const sl = app.slicerInst();
    const r = step_grid.gridSelectionRange(u16, app.slicer_visual_anchor, app.slicer_cursor[1], app.slicer_grid.ticks(), sl.step_count);
    app.last_edit = .{ .slicer_range_delete = .{
        .width = r.hi - r.lo + 1,
        .row_offset = step_grid.rowOffset(app.slicer_visual_slice_anchor, app.slicer_cursor[0]),
    } };
    deleteRange(app, r);
}

fn deleteRange(app: *App, r: step_grid.StepRange(u16)) void {
    history.recordSlicer(app, app.slicer_track);
    step_grid.clearRange(app.slicerInst(), sliceRange(app), r);
    app.setStatus("cleared {d} cells", .{step_grid.cellCount(r.hi - r.lo + 1, app.slicer_grid.ticks())});
    exitVisual(app);
}

/// Paste the range clipboard starting at the cursor step, overwriting
/// whatever already sits at each destination cell. A linewise (`V`) yank
/// keeps its own slice rows; a blockwise (`v`) one lands with its top row
/// on the cursor slice - see `step_grid.pasteBaseRow`.
fn pasteSelection(app: *App, reps: u32) void {
    const clip = app.slicer_range_clip orelse {
        app.setStatus("nothing yanked - select a range and y first", .{});
        exitVisual(app);
        return;
    };
    const sl = app.slicerInst();
    history.recordSlicer(app, app.slicer_track);
    const base_row = step_grid.pasteBaseRow(clip, app.slicer_cursor[0], sl.slice_count);
    const n = step_grid.pasteRangeDyn(sl, sl.slice_count, clip, app.slicer_cursor[1], base_row, reps);
    app.last_edit = .{ .slicer_range_paste = reps };
    const wanted = @as(u32, clip.width) * reps;
    if (n < wanted)
        app.setStatus("pasted {d} of {d} ticks - ran out of pattern", .{ n, wanted })
    else
        app.setStatus("pasted {d} cells", .{step_grid.cellCount(n, app.slicer_grid.ticks())});
    exitVisual(app);
}

/// `.`: replay the last compound edit (a visual range delete/paste) at the
/// current cursor.
fn repeatLastEdit(app: *App) void {
    switch (app.last_edit) {
        .slicer_range_delete => |v| {
            const sl = app.slicerInst();
            const hi: u16 = @min(sl.step_count -| 1, app.slicer_cursor[1] +| (v.width -| 1));
            app.slicer_visual_slice_anchor = step_grid.repeatRow(u8, v.row_offset, app.slicer_cursor[0], sl.slice_count);
            deleteRange(app, .{ .lo = app.slicer_cursor[1], .hi = hi });
        },
        .slicer_range_paste => |reps| pasteSelection(app, reps),
        else => app.setStatus("nothing to repeat", .{}),
    }
}

/// Click a step cell to toggle it; drag to paint. **Right**-click always
/// forces the cell off instead of toggling - see drum.zig's `handleMouse`
/// doc comment for why a right-drag beats a left-drag for erasing a run of
/// steps. Scroll moves the step cursor, or - over the gutter - the slice
/// cursor. **Shift**+scroll moves slices from anywhere; **Ctrl**+scroll over
/// grid jumps by beat. Over an active hit, **Alt**+wheel changes microtiming,
/// **Alt+Shift** velocity, and **Alt+Ctrl** tuning. **Shift**+click accents.
pub fn handleMouse(app: *App, ev: modal_mod.MouseEvent, row: usize) void {
    const sl = app.slicerInst();
    switch (ev.kind) {
        .scroll_up, .scroll_down => {
            const delta: i32 = if (ev.kind == .scroll_up) -1 else 1;
            if (!ev.alt) {
                if (ev.shift or ev.x < gutter)
                    moveSlice(app, delta)
                else if (ev.ctrl)
                    jumpBar(app, delta)
                else
                    moveStep(app, delta);
                return;
            }
        },
        else => {},
    }

    // The paint stroke outlives the row checks below - a release above the
    // grid or past the last slice still has to end it, or the next press
    // keeps painting the state this one left armed. Same rule
    // piano.zig's handleMouse spells out.
    if (ev.kind == .release or ev.kind == .press) app.grid_note_drag = null;
    if (ev.kind == .release) {
        app.slicer_paint_state = null;
        return;
    }

    if (row < grid_top or row >= grid_top + bankRows(sl.slice_count)) return;
    const bank_start = step_grid.bankWindow(app.slicer_cursor[0], 1);
    const slice = bank_start + (row - grid_top);
    if (slice >= sl.slice_count) return;

    if (ev.kind == .scroll_up or ev.kind == .scroll_down) {
        const cell = step_grid.stepAt(u16, gutter, 3, app.slicer_step_scroll, sl.step_count, sl.steps_per_beat, app.slicer_grid.ticks(), ev.x) orelse return;
        const step = step_grid.cellNote(sl.midi[slice], cell, app.slicer_grid.ticks()) orelse return;
        app.slicer_cursor = .{ @intCast(slice), step };
        const delta: i32 = if (ev.kind == .scroll_up) 1 else -1;
        history.recordSlicer(app, app.slicer_track);
        if (ev.ctrl)
            sl.nudgeStepTune(@intCast(slice), step, delta)
        else if (ev.shift)
            sl.nudgeStepVel(@intCast(slice), step, delta)
        else
            sl.nudgeStepMicro(@intCast(slice), step, delta);
        app.dirty = true;
        return;
    }

    switch (ev.kind) {
        .press => {
            app.slicer_cursor[0] = @intCast(slice);
            const step = step_grid.stepAt(u16, gutter, 3, app.slicer_step_scroll, sl.step_count, sl.steps_per_beat, app.slicer_grid.ticks(), ev.x) orelse {
                app.slicer_paint_state = null;
                return;
            };
            app.slicer_cursor[1] = step;
            history.recordSlicer(app, app.slicer_track);
            app.slicer_paint_state = step_grid.beginStroke(app, sl, @intCast(slice), step, app.slicer_grid.ticks(), ev);
        },
        .drag => {
            const step = step_grid.stepAt(u16, gutter, 3, app.slicer_step_scroll, sl.step_count, sl.steps_per_beat, app.slicer_grid.ticks(), ev.x) orelse return;
            if (app.grid_note_drag) |*drag| return drag.update(sl, @intCast(slice), step, app.slicer_grid.ticks());
            const state = app.slicer_paint_state orelse return;
            app.slicer_cursor = .{ @intCast(slice), step };
            step_grid.paint(sl, @intCast(slice), step, app.slicer_grid.ticks(), state);
        },
        else => {},
    }
}
