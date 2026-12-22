//! Drum-grid input: step/pad cursor, step + velocity toggles, pattern
//! variants, swing, choke groups, yank/paste, visual-mode range select
//! (v, then y/d/p), and operator+motion grammar (x/w/b/d/y - see the
//! step/bar/pattern hierarchy on the operator-pending block below). The
//! render half lives in views/drum.zig; the machine itself in
//! dsp/drum_sampler.zig.

const std = @import("std");
const ws = @import("wstudio");
const modal_mod = ws.input;
const DrumMachine = ws.dsp.DrumMachine;
const app_mod = @import("../app.zig");
const App = app_mod.App;
const StepRangeClip = app_mod.StepRangeClip;
const history = @import("../history.zig");
const spectrum = @import("fx_editor.zig");
const preset_picker = @import("preset_picker.zig");
const step_grid = @import("step_grid.zig");

/// Keep step columns aligned across banks and mouse hit-testing when a
/// mixed kit needs more than the usual eight columns for its labels.
pub fn gutterWidth(dm: *const DrumMachine) usize {
    var width: usize = 8;
    for (&dm.pads) |*pad| {
        if (pad.*) |*s| width = @max(width, s.clipName().len);
    }
    return width + 2;
}

pub const pads_per_bank = step_grid.rows_per_bank;

/// How many 8-pad banks the grid stacks at once: tall terminals show 2/4/8
/// banks instead of leaving the rows blank. Snapped to divisors of the bank
/// count so the paging groups always align. Every bank after the first
/// costs pads_per_bank + 1 rows (a dim rule marks the bank boundary).
/// `rows` is the view's content-row budget (drawDrumGrid's
/// `rows` / handleMouse's view_rows); pad rows fit while used = title(1) +
/// header(1) + bank rows + 2 stays inside rows - 4.
pub fn banksShown(rows: usize) usize {
    const budget = rows -| 8;
    inline for ([_]usize{ 8, 4, 2 }) |n| {
        if (n * pads_per_bank + (n - 1) <= budget) return n;
    }
    return 1;
}

/// First pad of the window showing the bank group that contains `cur_pad`
/// (always a multiple of pads_per_bank). Shared with views/drum.zig's
/// rendering - keep both on this helper.
pub fn bankWindowStart(cur_pad: u8, rows: usize) usize {
    return step_grid.bankWindow(cur_pad, banksShown(rows));
}

pub fn handleKey(app: *App, key: modal_mod.Key) bool {
    const pad = &app.drum_cursor[0];
    const step = &app.drum_cursor[1];

    // Visual mode: a step-range selection spanning every pad. Motions and
    // range y/d/p live in handleVisual; everything else is swallowed so a
    // stray keypress can't jump views mid-selection.
    if (app.modal.mode == .visual) return handleVisual(app, key);

    // Operator-pending: d/y + time motion, shared grammar
    // (docs/editing-grammar.md). Line tier is per-pad here: dd clears just
    // the cursor pad's row (same as X); yy stays the whole-pattern yank.
    if (app.drum_op_pending) |op| {
        app.drum_op_pending = null;
        switch (key) {
            // zig fmt: off
            .escape => { app.drum_visual_anchor = null; app.setStatus("cancelled", .{}); return true; },
            .char => |c| switch (c) {
                '0' => {
                    if (app.modal.count > 0) { app.drum_op_pending = op; return false; }
                    step.* = 0;
                    finishOperator(app, op);
                    return true;
                },
                '1'...'9' => { app.drum_op_pending = op; return false; },
                'd', 'y' => {
                    if (c == op) {
                        if (op == 'd') clearPadRow(app) else yankWholePattern(app);
                    } else app.setStatus("cancelled", .{});
                    return true;
                },
                'h' => { moveStep(app, -app.takeCount()); finishOperator(app, op); return true; },
                'l' => { moveStep(app, app.takeCount()); finishOperator(app, op); return true; },
                'H' => { moveStep(app, -4 * app.takeCount()); finishOperator(app, op); return true; },
                'L' => { moveStep(app, 4 * app.takeCount()); finishOperator(app, op); return true; },
                'g' => { app.drum_cursor[1] = 0; finishOperator(app, op); return true; },
                'G' => {
                    const dm = app.drumMachine();
                    step.* = @intCast(step_grid.lastGridStep(app.drum_grid.ticks(), dm.step_count));
                    finishOperator(app, op);
                    return true;
                },
                // dw/yw act on exactly the bar(s) through the end of the
                // nth bar forward, not w's raw landing step (see
                // piano.zig's identical comment - same vim dw nuance).
                'w' => { operatorBarForward(app, app.takeCount()); finishOperator(app, op); return true; },
                'b' => { operatorBarBackward(app, app.takeCount()); finishOperator(app, op); return true; },
                else => { app.drum_visual_anchor = null; app.setStatus("cancelled", .{}); return true; },
            },
            else => { app.drum_visual_anchor = null; app.setStatus("cancelled", .{}); return true; },
        }
    }

    // Multi-key prefixes (docs/editing-grammar.md): `g` and `z` armed below
    // drain on the next key (gg = pattern start, gG = last step, zg = finer
    // grid, zG = coarser). An unknown pair falls through, so a prefix never
    // eats a key it doesn't own.
    if (app.takePrefix(key)) |p| switch (p) {
        'g' => switch (key.char) {
            '[', ']' => {
                const hit = activeStep(app) orelse return true;
                app.modal.count = app.pending_prefix_count;
                const delta = @as(i32, @intCast(app.drum_grid.ticks())) * app.takeCount();
                step_grid.nudgeLength(hit.drum.midi[hit.pad], hit.step, if (key.char == '[') -delta else delta);
                return true;
            },
            'g' => { app.drum_cursor[1] = 0; return true; },
            'N' => { addBlankVariant(app); return true; },
            '0' => {
                if (app.modal.count > 0) return false;
                app.drum_cursor[1] = 0;
                return true;
            },
            'G' => {
                const dm = app.drumMachine();
                step.* = @intCast(step_grid.lastGridStep(app.drum_grid.ticks(), dm.step_count));
                return true;
            },
            else => {},
        },
        'z' => switch (key.char) {
            'g' => { zoom(app, 1); return true; },
            'G' => { zoom(app, -1); return true; },
            else => {},
        },
        else => {},
    };

    // A held Enter shapes the new note like a piano-roll stamp.
    // Releasing enter drops it (`.enter_release`, from frontends that can
    // see key-up), so a quick tap is just a plain stamp with no lingering
    // mode; legacy terminals never send the release, so enter/esc still
    // drop explicitly and any other key drops first and is then handled
    // normally below.
    if (app.drum_stamp) {
        switch (key) {
            .escape => { app.drum_stamp = false; app.setStatus("step dropped", .{}); return true; },
            .enter => { app.drum_stamp = false; app.setStatus("step dropped", .{}); return true; },
            .enter_release => { app.drum_stamp = false; app.setStatus("step dropped", .{}); return true; },
            .char => |c| switch (c) {
                'h', 'l' => {
                    const delta: i32 = @intCast(app.drum_grid.ticks());
                    if (app.drumMachine().stepActive(@intCast(pad.*), step.*))
                        step_grid.nudgeLength(app.drumMachine().midi[pad.*], step.*, if (c == 'h') -delta else delta);
                    return true;
                },
                'j' => { stampNudgeVel(app, -1); return true; },
                'k' => { stampNudgeVel(app, 1); return true; },
                else => app.drum_stamp = false,
            },
            else => app.drum_stamp = false,
        }
    }

    switch (key) {
        .escape => { app.view = .tracks; return true; },
        // enter toggles the step; a fresh activation starts a stamp session
        // (see above); space falls through to transport play/pause.
        .enter => {
            history.recordDrum(app, app.drum_track);
            const dm = app.drumMachine();
            if (dm.stepActive(@intCast(pad.*), step.*))
                dm.toggleStep(@intCast(pad.*), step.*)
            else
                step_grid.drawNote(dm, @intCast(pad.*), step.*, app.drum_grid.ticks(), DrumMachine.vel_full);
            if (dm.stepActive(@intCast(pad.*), step.*)) {
                app.drum_stamp = true;
                app.setStatus("stamping - hold: h/l length, j/k velocity; release/esc drops", .{});
            }
            return true;
        },
        .ctrl_r => { history.doRedo(app); return true; },
        // zig fmt: on
        .char => |c| {
            switch (c) {
                // 'i' falls through to modal.handle (the .char default
                // below): insert mode then owns every key as qwerty pad
                // triggers, which is what makes recordNote reachable.
                'h' => moveStep(app, -app.takeCount()),
                'l' => moveStep(app, app.takeCount()),
                'H' => moveStep(app, -4 * app.takeCount()),
                'L' => moveStep(app, 4 * app.takeCount()),
                'k' => movePad(app, -app.takeCount()),
                'j' => movePad(app, app.takeCount()),
                // J/K jump a whole bank of 8 pads at once - MPC-style paging
                // rather than a smooth scroll (views/drum.zig windows the
                // grid to the cursor's bank, floor(pad/8)).
                'K' => movePad(app, -8 * app.takeCount()),
                'J' => movePad(app, 8 * app.takeCount()),
                '0' => {
                    if (app.modal.count > 0) return false;
                    step.* = 0;
                },
                // g/G are a two-key pair (gg = pattern start, gG = last
                // step): 'g' arms the prefix, the follow-up key drains it
                // above. Choke-group cycling - that used to squat on 'G' -
                // lives on 'C' instead (see below).
                'g' => {
                    _ = app.armPrefix('g');
                },
                // Advancing entry complements Enter's stationary toggle: a
                // count leaves space before the next hit (4n = every beat).
                'n' => stepEnter(app),
                // w/b: vim's word motion, one tier up from h/l's step
                // ("char") granularity - jump to the start of the
                // next/current-or-previous beat.
                'w' => jumpBar(app, app.takeCount()),
                'b' => jumpBar(app, -app.takeCount()),
                // z/Z are a two-key pair (zg = finer grid, zG = coarser):
                // 'z' arms the prefix, the follow-up key drains it above.
                'z' => {
                    _ = app.armPrefix('z');
                },
                'a' => {
                    _ = app.session.engine.send(.{ .note_on = .{
                        .track = app.drum_track,
                        .note = @intCast(pad.*),
                        .velocity = app.default_velocity,
                    } });
                    app.setStatus("preview: pad {d}", .{pad.* + 1});
                },
                // Resize by a whole beat, not a single step -
                // one cell would make resize duration change with grid zoom.
                // Trailing notes past a shrink are dropped (see setStepCount's doc).
                '-' => {
                    const dm = app.drumMachine();
                    history.recordDrum(app, app.drum_track);
                    dm.setStepCount(step_grid.resizeByUnits(dm.step_count, step_grid.barSteps(app.session.project.quarterBeatsPerBar(), dm.steps_per_beat), app.takeCount(), false));
                    step_grid.clampToGrid(step, app.drum_grid.ticks(), dm.step_count);
                },
                '+' => {
                    const dm = app.drumMachine();
                    history.recordDrum(app, app.drum_track);
                    dm.setStepCount(step_grid.resizeByUnits(dm.step_count, step_grid.barSteps(app.session.project.quarterBeatsPerBar(), dm.steps_per_beat), app.takeCount(), true));
                },
                'E' => doublePattern(app),
                'c', '{', '}' => {
                    const hit = activeStep(app) orelse return true;
                    if (c == 'c')
                        hit.drum.cycleStepVel(hit.pad, hit.step)
                    else
                        hit.drum.nudgeStepVel(hit.pad, hit.step, if (c == '{') -app.takeCount() else app.takeCount());
                    app.setStatus("vel {d}", .{hit.drum.stepVel(hit.pad, hit.step)});
                },
                // (/): per-step tune, the same fine-nudge shape {/} has for
                // velocity - one hit detuned without touching the pad every
                // other hit on that row shares.
                '(' => nudgeTune(app, -app.takeCount()),
                ')' => nudgeTune(app, app.takeCount()),
                // m/M: this pad's own loop length, independent of the
                // pattern's (-/+). A shorter row wraps early and drifts
                // against the others - polymeter. :pad-len sets it exactly.
                'm' => nudgePadLen(app, -app.takeCount()),
                'M' => nudgePadLen(app, app.takeCount()),
                // %/T: the two halves of a trig condition on the step under
                // the cursor - fire chance and the conditional rule. ! flips
                // the machine-wide fill switch the FILL rules read.
                // r: pack the step into a roll (off/2/3/4/6/8 hits), spaced
                // across the step's own duration - Elektron's Retrig.
                'r' => cycleStepRetrig(app),
                // ;/': drag this one hit early or late, in percent of a step.
                // Swing shifts every off-beat by the same amount; this is the
                // per-hit version.
                ';' => nudgeMicro(app, -app.takeCount()),
                '\'' => nudgeMicro(app, app.takeCount()),
                '%' => cycleStepProb(app),
                'T' => cycleStepCond(app, app.takeCount()),
                '!' => {
                    const dm = app.drumMachine();
                    const on = dm.toggleFill();
                    app.setStatus("fill {s}", .{if (on) "ON" else "off"});
                },
                // v: blockwise - a (pad, step) rectangle, one pad tall until
                // j/k grow it. V: linewise - the step range across every pad,
                // which is what visual mode did unconditionally before the
                // pad axis existed. See step_grid.rowRange.
                'v' => step_grid.enterVisual(app, &app.drum_visual_anchor, &app.drum_visual_pad_anchor, step.*, @as(u8, @intCast(pad.*)), true, "pad"),
                'V' => step_grid.enterVisual(app, &app.drum_visual_anchor, &app.drum_visual_pad_anchor, step.*, @as(u8, @intCast(pad.*)), false, "pad"),
                // x: vim's char-delete - clears just the (pad, step) under
                // the cursor, instantly, no operator needed.
                'x' => clearCursorStep(app),
                // d is an operator (see armOperator) - dd clears the cursor
                // pad's row (like X), d + a motion (h/l/H/L/g/G/w/b) clears
                // the range it covers.
                'd' => armOperator(app, 'd'),
                '<' => adjustSwing(app, -1.0),
                '>' => adjustSwing(app, 1.0),
                'C' => cycleChokeGroup(app, @intCast(pad.*)),
                'X' => {
                    history.recordDrum(app, app.drum_track);
                    app.drumMachine().clearPad(@intCast(pad.*));
                },
                'F' => {
                    history.recordDrum(app, app.drum_track);
                    step_grid.fillRow(app.drumMachine(), @intCast(pad.*), app.drum_grid.ticks());
                },
                'u' => history.doUndo(app),
                'U' => history.doRedo(app),
                'y' => armOperator(app, 'y'),
                // p/P both paste the most recent yank (no linewise before/
                // after distinction): after yy a whole-pattern replace,
                // after a visual/operator range yank the range lands at the
                // cursor step.
                'p', 'P' => {
                    if (app.drum_last_yank == .range) {
                        pasteSelection(app);
                    } else if (app.drum_clip) |clip| {
                        const dm = app.drumMachine();
                        history.recordDrum(app, app.drum_track);
                        dm.applyVariant(clip);
                        step_grid.clampToGrid(step, app.drum_grid.ticks(), dm.step_count);
                        app.setStatus("pasted into pattern {c}", .{DrumMachine.variantLetter(dm.variant)});
                    } else app.setStatus("nothing yanked - y copies the pattern", .{});
                },
                '.' => repeatLastEdit(app),
                // zig fmt: off
                '[' => { cycleVariant(app, -1); },
                ']' => { cycleVariant(app, 1); },
                // zig fmt: on
                'N' => {
                    const dm = app.drumMachine();
                    const src = dm.variant;
                    if (dm.variant_count < DrumMachine.max_variants)
                        history.recordDrum(app, app.drum_track);
                    if (dm.addVariant())
                        app.setStatus("new pattern {c} (copy of {c})", .{
                            DrumMachine.variantLetter(dm.variant),
                            DrumMachine.variantLetter(src),
                        })
                    else
                        app.setStatus("pattern bank full ({d} max)", .{DrumMachine.max_variants});
                },
                'D' => {
                    const dm = app.drumMachine();
                    if (dm.variant_count > 1)
                        history.recordDrum(app, app.drum_track);
                    if (dm.removeVariant()) {
                        step_grid.clampToGrid(step, app.drum_grid.ticks(), dm.step_count);
                        app.setStatus("deleted pattern - now on {c}", .{DrumMachine.variantLetter(dm.variant)});
                    } else app.setStatus("can't delete the only pattern", .{});
                },
                // zig fmt: off
                's' => { spectrum.switchToTrack(app, app.drum_track); return true; },
                // f browses kit variants - same apply path as :drum-kit.
                'f' => { preset_picker.open(app, .drum, app.drum_track); return true; },
                'R' => { startPadRenamePrompt(app); return true; },
                // zig fmt: on
                'e' => {
                    app.sampler_target = .{ .drum = app.drum_track };
                    app.sampler_param = 0;
                    app.sampler_return = .drum_grid;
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

/// Live recording: insert-mode pad hits land here (via `App.applyAction`'s
/// `.note` handler; the pitch carries the pad index mod max_pads) while
/// the transport rolls; stopped transport = pure audition. Quantizes to
/// `DrumMachine.currentStep()`, the audio thread's own step counter
/// (already correct under swing and song/live mode alike, unlike
/// recomputing from frames/tempo by hand), skips already-active steps,
/// and moves the cursor to where the take lands.
pub fn recordNote(app: *App, pitch: u7, vel: u8) void {
    if (app.drum_track >= app.session.racks.items.len) return;
    if (app.session.racks.items[app.drum_track].instrument != .drum_machine) return;
    const snap = app.session.engine.uiSnapshot();
    if (!snap.playing or !app.recordingPositionAllowed(snap.position_frames)) return;
    const dm = app.drumMachine();
    const pad: u8 = @intCast(pitch % DrumMachine.max_pads);
    const step = dm.currentStep();
    if (dm.stepActive(pad, step)) return;
    history.recordDrum(app, app.drum_track);
    step_grid.drawNote(dm, pad, step, app.drum_grid.ticks(), vel);
    app.drum_cursor = .{ pad, step };
    app.setStatus("rec: pad {d} step {d}", .{ pad + 1, step + 1 });
}

/// j/k during a stamp session (see the `drum_stamp` block in handleKey):
/// nudge the just-placed step's velocity by one, same path `{`/`}` use.
/// Drops the session instead if the step somehow isn't there any more.
fn stampNudgeVel(app: *App, delta: i32) void {
    const dm = app.drumMachine();
    const pad: u8 = @intCast(app.drum_cursor[0]);
    const step = app.drum_cursor[1];
    if (!dm.stepActive(pad, step)) {
        app.drum_stamp = false;
        return;
    }
    history.recordDrum(app, app.drum_track);
    dm.nudgeStepVel(pad, step, delta);
    app.setStatus("vel {d}", .{dm.stepVel(pad, step)});
}

/// Move the step cursor by `delta` grid cells, clamped to the last whole cell
/// of the pattern - see step_grid.moveGridClamped on why the clamp has to be
/// grid-aware rather than `step_count - 1`.
fn moveStep(app: *App, delta: i32) void {
    step_grid.moveGridClamped(&app.drum_cursor[1], delta, app.drum_grid.ticks(), app.drumMachine().step_count);
}

/// Move the pad cursor by `delta` rows, clamped to the pad count.
fn movePad(app: *App, delta: i32) void {
    step_grid.moveClamped(&app.drum_cursor[0], delta, DrumMachine.max_pads);
}

fn stepEnter(app: *App) void {
    const dm = app.drumMachine();
    const pad: u8 = @intCast(app.drum_cursor[0]);
    const step = app.drum_cursor[1];
    if (!dm.stepActive(pad, step)) {
        history.recordDrum(app, app.drum_track);
        step_grid.drawNote(dm, pad, step, app.drum_grid.ticks(), DrumMachine.vel_full);
    }
    moveStep(app, app.takeCount());
}

fn doublePattern(app: *App) void {
    const dm = app.drumMachine();
    if (dm.step_count > DrumMachine.max_steps / 2) {
        app.setStatus("can't double {d} steps ({d} max)", .{ dm.step_count, DrumMachine.max_steps });
        return;
    }
    history.recordDrum(app, app.drum_track);
    _ = step_grid.doublePattern(dm, DrumMachine.max_pads, DrumMachine.max_steps);
    app.setStatus("doubled loop to {d} steps", .{dm.step_count});
}

fn zoom(app: *App, delta: i8) void {
    const next = if (delta > 0) app.drum_grid.finer() else app.drum_grid.coarser();
    if (next == app.drum_grid) return;
    app.drum_grid = next;
    // A coarser grid can leave the cursor between columns, which would stamp
    // hits onto steps the grid no longer draws - snap it to the new cell.
    moveStep(app, 0);
    app.setStatus("grid: {s}", .{app.drum_grid.label()});
}

/// w/b: jump the step cursor `delta` beats forward/back.
fn jumpBar(app: *App, delta: i32) void {
    const dm = app.drumMachine();
    step_grid.jumpBar(&app.drum_cursor[1], delta, dm.step_count, dm.steps_per_beat);
}

/// dw/yw's range end - see step_grid.operatorBarForward.
fn operatorBarForward(app: *App, n: i32) void {
    const dm = app.drumMachine();
    step_grid.operatorBarForward(&app.drum_cursor[1], n, dm.step_count, dm.steps_per_beat);
}

/// db/yb's range start - see step_grid.operatorBarBackward.
fn operatorBarBackward(app: *App, n: i32) void {
    const dm = app.drumMachine();
    step_grid.operatorBarBackward(&app.drum_cursor[1], n, dm.step_count, dm.steps_per_beat);
}

/// Arm `d`/`y` as a pending operator - see docs/editing-grammar.md.
fn armOperator(app: *App, op: u8) void {
    step_grid.armOperator(app, &app.drum_visual_anchor, &app.drum_visual_pad_anchor, &app.drum_cursor[1], &app.drum_op_pending, op, "pad");
}

/// Run the armed operator over anchor-to-cursor.
fn finishOperator(app: *App, op: u8) void {
    if (op == 'd') deleteSelection(app) else yankSelection(app);
}

const ActiveStep = struct { drum: *DrumMachine, pad: u8, step: u16 };

fn activeStep(app: *App) ?ActiveStep {
    const drum = app.drumMachine();
    const pad: u8 = @intCast(app.drum_cursor[0]);
    const step = step_grid.cellNote(drum.midi[pad], app.drum_cursor[1], app.drum_grid.ticks()) orelse {
        app.setStatus("no step here - enter places one", .{});
        return null;
    };
    history.recordDrum(app, app.drum_track);
    return .{ .drum = drum, .pad = pad, .step = step };
}

/// `(`/`)`: transpose the hit under the cursor by `delta` semitones, the
/// per-step counterpart to the pad's own pitch param.
fn nudgeTune(app: *App, delta: i32) void {
    const hit = activeStep(app) orelse return;
    hit.drum.nudgeStepTune(hit.pad, hit.step, delta);
    const semis = hit.drum.stepTune(hit.pad, hit.step);
    app.setStatus("tune {s}{d} st", .{ if (semis > 0) "+" else "", semis });
}

/// `;`/`'`: shift the hit under the cursor early or late, in percent of a
/// step (±50, half a step either way).
fn nudgeMicro(app: *App, delta: i32) void {
    const hit = activeStep(app) orelse return;
    hit.drum.nudgeStepMicro(hit.pad, hit.step, delta);
    app.dirty = true;
    const pct = hit.drum.stepMicro(hit.pad, hit.step);
    app.setStatus("micro {s}{d}%", .{ if (pct > 0) "+" else "", pct });
}

/// `r`: step the hit under the cursor through the roll sizes.
fn cycleStepRetrig(app: *App) void {
    const hit = activeStep(app) orelse return;
    hit.drum.cycleStepRetrig(hit.pad, hit.step);
    app.dirty = true;
    const n = hit.drum.stepRetrig(hit.pad, hit.step);
    if (n < 2) app.setStatus("roll off", .{}) else app.setStatus("roll x{d}", .{n});
}

/// `%`: step the hit under the cursor through the fire-chance presets.
fn cycleStepProb(app: *App) void {
    const hit = activeStep(app) orelse return;
    hit.drum.cycleStepProb(hit.pad, hit.step);
    app.dirty = true;
    app.setStatus("chance {d}%", .{hit.drum.stepProb(hit.pad, hit.step)});
}

/// `T`: walk the hit's trig condition (1ST, FILL, the A:B ratios).
fn cycleStepCond(app: *App, delta: i32) void {
    const hit = activeStep(app) orelse return;
    hit.drum.cycleStepCond(hit.pad, hit.step, delta);
    app.dirty = true;
    app.setStatus("cond {s}", .{hit.drum.stepCond(hit.pad, hit.step).label()});
}

/// `m`/`M`: shrink/grow the cursor pad's own loop length. Reaching the
/// pattern length puts the row back on "follows the pattern".
fn nudgePadLen(app: *App, delta: i32) void {
    const dm = app.drumMachine();
    const pad: u8 = @intCast(app.drum_cursor[0]);
    history.recordDrum(app, app.drum_track);
    dm.nudgePadLen(pad, delta);
    app.dirty = true;
    if (dm.pad_len[pad] == 0)
        app.setStatus("pad loop: follows pattern ({d})", .{dm.step_count})
    else
        app.setStatus("pad loop: {d}/{d} steps", .{ dm.pad_len[pad], dm.step_count });
}

/// `x`: vim's char-delete - clears just the (pad, step) under the cursor,
/// instantly, no operator needed.
fn clearCursorStep(app: *App) void {
    const hit = activeStep(app) orelse return;
    hit.drum.toggleStep(hit.pad, hit.step);
    app.setStatus("cleared step", .{});
}

/// `gN`: a new pattern of the same length with no hits, where `N` copies.
fn addBlankVariant(app: *App) void {
    const dm = app.drumMachine();
    if (dm.variant_count < DrumMachine.max_variants) history.recordDrum(app, app.drum_track);
    if (!dm.addVariant()) return app.setStatus("pattern bank full ({d} max)", .{DrumMachine.max_variants});
    _ = dm.clearGrid();
    app.setStatus("new pattern {c} (blank)", .{DrumMachine.variantLetter(dm.variant)});
}

/// `dd`: clear every step on the cursor pad's row - vim's line-delete,
/// where a "line" is one pad across the whole pattern (the same clear `X`
/// does). Whole-pattern clears are a full-range visual d; pad-by-time
/// selections are visual mode's job.
fn clearPadRow(app: *App) void {
    const dm = app.drumMachine();
    const pad: u8 = @intCast(app.drum_cursor[0]);
    history.recordDrum(app, app.drum_track);
    dm.clearPad(pad);
    app.setStatus("cleared pad {d}'s row", .{@as(u32, pad) + 1});
}

/// `yy`: yank the whole current pattern variant (the pre-grammar instant
/// `y` action). `variantData` returns a borrowed view into the live
/// machine - dupe it before storing, or clearing/editing the live pad
/// afterward would silently corrupt the yanked clip too (they'd share the
/// same heap slices). Frees whatever was yanked before.
fn yankWholePattern(app: *App) void {
    const dm = app.drumMachine();
    const v = dm.variantData(dm.variant);
    const fresh = DrumMachine.dupeMidi(app.allocator, &v.midi) catch return;
    if (app.drum_clip) |*old| DrumMachine.freeMidi(app.allocator, &old.midi);
    app.drum_clip = .{ .midi = fresh, .step_count = v.step_count, .steps_per_beat = v.steps_per_beat };
    app.drum_last_yank = .pattern;
    app.setStatus("yanked pattern {c}", .{DrumMachine.variantLetter(dm.variant)});
}

/// Visual mode's reduced key set - see docs/editing-grammar.md for the
/// swallow-everything-else and digits-fall-through rules every editor shares.
fn handleVisual(app: *App, key: modal_mod.Key) bool {
    if (app.drum_visual_edit) return handleVisualEdit(app, key);
    switch (key) {
        // zig fmt: off
        .escape => { exitVisual(app); app.setStatus("selection cancelled", .{}); return true; },
        .enter => { app.drum_visual_edit = true; app.setStatus("editing hits: hjkl/HJKL move, [] length, r reverse, i invert; {{}} velocity, () tune, ;' timing, R roll, % chance, T condition", .{}); return true; },
        .char => |c| switch (c) {
            'h' => { moveStep(app, -app.takeCount()); return true; },
            'l' => { moveStep(app, app.takeCount()); return true; },
            'H' => { moveStep(app, -4 * app.takeCount()); return true; },
            'L' => { moveStep(app, 4 * app.takeCount()); return true; },
            'j' => { movePad(app, app.takeCount()); return true; },
            'k' => { movePad(app, -app.takeCount()); return true; },
            'J' => { movePad(app, 8 * app.takeCount()); return true; },
            'K' => { movePad(app, -8 * app.takeCount()); return true; },
            'w' => { jumpBar(app, app.takeCount()); return true; },
            'b' => { jumpBar(app, -app.takeCount()); return true; },
            'g' => { app.drum_cursor[1] = 0; return true; },
            'G' => {
                const dm = app.drumMachine();
                app.drum_cursor[1] = @intCast(step_grid.lastGridStep(app.drum_grid.ticks(), dm.step_count));
                return true;
            },
            // vim's `o`: bounce the cursor to the selection's other corner so
            // it can extend in the opposite direction (same in every grid
            // editor's visual mode). Blockwise selections bounce both axes,
            // so the opposite corner of the rectangle is what you land on.
            'o' => {
                if (app.drum_visual_anchor) |a| {
                    app.drum_visual_anchor = app.drum_cursor[1];
                    app.drum_cursor[1] = a;
                }
                if (app.drum_visual_pad_anchor) |a| {
                    app.drum_visual_pad_anchor = @intCast(app.drum_cursor[0]);
                    app.drum_cursor[0] = a;
                }
                return true;
            },
            'y' => { yankSelection(app); return true; },
            'd' => { deleteSelection(app); return true; },
            'p', 'P' => { pasteSelection(app); return true; },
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
            app.drum_visual_edit = false;
            app.setStatus("visual selection", .{});
        },
        .char => |c| switch (c) {
            'h' => transformSelection(app, .shift, 0, -@as(i32, @intCast(app.drum_grid.ticks())) * app.takeCount()),
            'l' => transformSelection(app, .shift, 0, @as(i32, @intCast(app.drum_grid.ticks())) * app.takeCount()),
            'H' => transformSelection(app, .shift, 0, -4 * @as(i32, @intCast(app.drum_grid.ticks())) * app.takeCount()),
            'L' => transformSelection(app, .shift, 0, 4 * @as(i32, @intCast(app.drum_grid.ticks())) * app.takeCount()),
            'j' => transformSelection(app, .shift, app.takeCount(), 0),
            'k' => transformSelection(app, .shift, -app.takeCount(), 0),
            'J' => transformSelection(app, .shift, 8 * app.takeCount(), 0),
            'K' => transformSelection(app, .shift, -8 * app.takeCount(), 0),
            '{' => editSelection(app, .velocity, -app.takeCount()),
            '}' => editSelection(app, .velocity, app.takeCount()),
            '(' => editSelection(app, .tune, -app.takeCount()),
            ')' => editSelection(app, .tune, app.takeCount()),
            ';' => editSelection(app, .micro, -app.takeCount()),
            '\'' => editSelection(app, .micro, app.takeCount()),
            '[' => editSelection(app, .length, -@as(i32, @intCast(app.drum_grid.ticks())) * app.takeCount()),
            ']' => editSelection(app, .length, @as(i32, @intCast(app.drum_grid.ticks())) * app.takeCount()),
            'r' => transformSelection(app, .reverse, 0, 0),
            'i' => transformSelection(app, .invert, 0, 0),
            'R' => editSelection(app, .retrig, 1),
            '%' => editSelection(app, .probability, 1),
            'T' => editSelection(app, .condition, app.takeCount()),
            '0'...'9' => return false,
            else => {},
        },
        else => {},
    }
    return true;
}

const SelectionTransform = enum { shift, reverse, invert };

fn transformSelection(app: *App, transform: SelectionTransform, drow: i32, dstep: i32) void {
    const dm = app.drumMachine();
    const range = step_grid.gridSelectionRange(u16, app.drum_visual_anchor, app.drum_cursor[1], app.drum_grid.ticks(), dm.step_count);
    const rows = padRange(app);
    var entry = history.captureDrum(app, app.drum_track);
    const changed = switch (transform) {
        .shift => dm.shiftRange(@intCast(rows.lo), @intCast(rows.hi), range.lo, range.hi, drow, dstep) orelse {
            if (entry) |*e| e.deinit(app.allocator);
            app.setStatus("can't move - selection would leave the grid", .{});
            return;
        },
        .reverse => dm.reverseRange(@intCast(rows.lo), @intCast(rows.hi), range.lo, range.hi),
        .invert => dm.invertRange(@intCast(rows.lo), @intCast(rows.hi), range.lo, range.hi),
    };
    if (changed == 0) {
        if (entry) |*e| e.deinit(app.allocator);
        app.setStatus("no hits selected", .{});
        return;
    }
    history.push(app, entry);
    if (transform == .shift) {
        step_grid.moveClamped(&app.drum_cursor[0], drow, DrumMachine.max_pads);
        if (app.drum_visual_pad_anchor) |*a| step_grid.moveClamped(a, drow, DrumMachine.max_pads);
        step_grid.moveClamped(&app.drum_cursor[1], dstep, dm.step_count);
        if (app.drum_visual_anchor) |*a| step_grid.moveClamped(a, dstep, dm.step_count);
    }
    app.setStatus("edited {d} selected hit{s}", .{ changed, if (changed == 1) "" else "s" });
}

fn editSelection(app: *App, edit: step_grid.StepEdit, delta: i32) void {
    const dm = app.drumMachine();
    const range = step_grid.gridSelectionRange(u16, app.drum_visual_anchor, app.drum_cursor[1], app.drum_grid.ticks(), dm.step_count);
    var entry = history.captureDrum(app, app.drum_track);
    const changed = step_grid.editRange(dm, padRange(app), range, edit, delta);
    if (changed == 0) {
        if (entry) |*e| e.deinit(app.allocator);
    } else {
        history.push(app, entry);
    }
    app.setStatus("edited {d} selected hit{s}", .{ changed, if (changed == 1) "" else "s" });
}

/// Leave visual mode, clearing the anchors so the selection can't linger.
fn exitVisual(app: *App) void {
    step_grid.exitVisual(app, &app.drum_visual_anchor, &app.drum_visual_pad_anchor);
    app.drum_visual_edit = false;
}

/// The pad band the selection covers: the anchor-to-cursor block under `v`,
/// every pad under `V` (a null anchor) - and every pad for the operator
/// forms too, which never set one.
fn padRange(app: *App) step_grid.RowRange {
    return step_grid.rowRange(u8, app.drum_visual_pad_anchor, @intCast(app.drum_cursor[0]), DrumMachine.max_pads);
}

/// Yank the selected pad band's steps within the selected range into the
/// range clipboard, rebased so the range's first step is bit 0. No width cap
/// - the clipboard is heap-allocated to fit the range (see `StepRangeClip`).
fn yankSelection(app: *App) void {
    const dm = app.drumMachine();
    const r = step_grid.gridSelectionRange(u16, app.drum_visual_anchor, app.drum_cursor[1], app.drum_grid.ticks(), dm.step_count);
    const rows = padRange(app);
    const clip = step_grid.yankRangeDyn(StepRangeClip, app.allocator, dm, rows, r) catch {
        app.setStatus("yank failed - out of memory", .{});
        exitVisual(app);
        return;
    };
    if (app.drum_range_clip) |*old| old.deinit(app.allocator);
    app.drum_range_clip = clip;
    app.drum_last_yank = .range;
    app.setStatus("yanked {d} steps x {d} pad(s)", .{ clip.width, rows.height() });
    exitVisual(app);
}

/// Clear the selected pad band's steps within the selected range.
fn deleteSelection(app: *App) void {
    const dm = app.drumMachine();
    const r = step_grid.gridSelectionRange(u16, app.drum_visual_anchor, app.drum_cursor[1], app.drum_grid.ticks(), dm.step_count);
    history.recordDrum(app, app.drum_track);
    step_grid.clearRange(dm, padRange(app), r);
    const width: u16 = r.hi - r.lo + 1;
    app.last_edit = .{ .drum_range_delete = .{ .width = width } };
    app.setStatus("cleared {d} steps", .{width});
    exitVisual(app);
}

/// Paste the range clipboard starting at the cursor step, overwriting
/// whatever already sits at each destination cell. A linewise (`V`) yank
/// keeps its own pad rows; a blockwise (`v`) one lands with its top row on
/// the cursor pad - see `step_grid.pasteBaseRow`.
fn pasteSelection(app: *App) void {
    const clip = app.drum_range_clip orelse {
        app.setStatus("nothing yanked - select a range and y first", .{});
        exitVisual(app);
        return;
    };
    const dm = app.drumMachine();
    history.recordDrum(app, app.drum_track);
    const base_row = step_grid.pasteBaseRow(clip, app.drum_cursor[0], DrumMachine.max_pads);
    const n = step_grid.pasteRangeDyn(dm, DrumMachine.max_pads, clip, app.drum_cursor[1], base_row);
    app.last_edit = .drum_range_paste;
    if (n < clip.width)
        app.setStatus("pasted {d} of {d} steps - ran out of pattern", .{ n, clip.width })
    else
        app.setStatus("pasted {d} steps", .{n});
    exitVisual(app);
}

/// `.`: replay the last compound edit (a visual range delete/paste) at the
/// current cursor. No-op ("nothing to repeat") if the last edit came from a
/// different editor or there wasn't one.
fn repeatLastEdit(app: *App) void {
    switch (app.last_edit) {
        .drum_range_delete => |v| {
            const dm = app.drumMachine();
            const hi: u16 = @min(dm.step_count -| 1, app.drum_cursor[1] +| (v.width -| 1));
            app.drum_visual_anchor = hi;
            deleteSelection(app);
        },
        .drum_range_paste => pasteSelection(app),
        else => app.setStatus("nothing to repeat", .{}),
    }
}

/// R opens the command prompt pre-filled with `:rename <n> ` for the
/// cursor pad - type the new name and hit enter (esc cancels), same
/// mechanism as the tracks view's own rename prompt. Pad index is 1-based,
/// matching the 1-8 direct pad-select keys.
fn startPadRenamePrompt(app: *App) void {
    app.modal.mode = .command;
    app.cmd_history_pos = app.cmd_history.items.len;
    const text = std.fmt.bufPrint(&app.modal.cmd_buf, "rename {d} ", .{app.drum_cursor[0] + 1}) catch return;
    app.modal.cmd_len = text.len;
    app.modal.cmd_cursor = text.len;
}

/// Nudge the drum machine's swing and echo the new value.
fn adjustSwing(app: *App, delta: f32) void {
    const dm = app.drumMachine();
    const before = dm.swing.load(.monotonic);
    dm.adjustSwing(delta);
    history.recordSwing(app, app.drum_track, before);
    app.setStatus("swing {d:.0}%", .{dm.swing.load(.monotonic)});
}

/// Step the cursor pad's choke group forward (none → 1..max → none). A
/// mixer-style param like swing - not undo-tracked.
fn cycleChokeGroup(app: *App, pad: u8) void {
    const dm = app.drumMachine();
    dm.cycleChokeGroup(pad);
    app.dirty = true;
    const g = dm.choke_group[pad];
    if (g == 0) app.setStatus("choke group: none", .{}) else app.setStatus("choke group: {d}", .{g});
}

/// Cycle the drum grid's active pattern variant, keeping the step cursor
/// inside the new variant's step count.
fn cycleVariant(app: *App, delta: i32) void {
    const dm = app.drumMachine();
    if (dm.variant_count <= 1) {
        app.setStatus("one pattern - N creates another", .{});
        return;
    }
    dm.cycleVariant(delta);
    app.dirty = true;
    step_grid.clampToGrid(&app.drum_cursor[1], app.drum_grid.ticks(), dm.step_count);
    app.setStatus("pattern {c} ({d}/{d})", .{
        DrumMachine.variantLetter(dm.variant), dm.variant + 1, dm.variant_count,
    });
}

/// Click a step cell to toggle it (same as enter); click the pad-name
/// gutter to just select that pad row. Dragging with the button held paints
/// (rather than toggles) every newly-entered cell to the state the initial
/// click produced - `setStep` is idempotent, so repeated motion events over
/// the same cell are harmless. **Right**-click always forces the cell off
/// instead of toggling, so a right-drag reliably erases a run of steps
/// regardless of each cell's starting state - unlike a left-drag, whose
/// paint state depends on whatever the first cell under the cursor happened
/// to be. Scroll moves the step cursor, or - over the gutter - the pad
/// cursor, regardless of which row the mouse sits on. **Shift**+scroll moves
/// pads from anywhere; **Ctrl**+scroll over grid jumps by beat. Over an
/// active hit, **Alt**+wheel changes microtiming, **Alt+Shift** velocity,
/// and **Alt+Ctrl** tuning. **Shift**+click writes a full-velocity accent.
/// Copy the drum grid into the arrangement stamp it was opened on (see
/// `App.drum_clip_link`). Runs every `App.tick` rather than after each edit
/// because grid edits arrive from keys, mouse, commands and undo alike; a
/// stamp is at most a few thousand steps, so the compare is cheap. Drops the
/// link once the grid moves to another pattern or the stamp is gone.
pub fn syncLinkedStamp(app: *App) void {
    const link = app.drum_clip_link orelse return;
    if (app.view != .drum_grid or link.track != app.drum_track) return;
    const lane = app.session.arrangement.lane(link.track) orelse {
        app.drum_clip_link = null;
        return;
    };
    const clip = lane.clipAt(link.start_tick) orelse {
        app.drum_clip_link = null;
        app.setStatus("stamp gone - editing the pattern now", .{});
        return;
    };
    if (clip.start_tick != link.start_tick or std.meta.activeTag(clip.content) != .drum or
        app.session.racks.items[link.track].instrument != .drum_machine)
    {
        app.drum_clip_link = null;
        return;
    }
    const stamp = &clip.content.drum;
    const dm = app.drumMachine();
    if (dm.variant != stamp.variant) {
        app.drum_clip_link = null;
        app.setStatus("left the stamp - editing pattern {c}", .{DrumMachine.variantLetter(dm.variant)});
        return;
    }
    if (stamp.step_count == dm.step_count and stamp.steps_per_beat == dm.steps_per_beat and midiEql(&stamp.midi, &dm.midi)) return;
    const fresh = DrumMachine.dupeMidi(app.allocator, &dm.midi) catch return;
    DrumMachine.freeMidi(app.allocator, &stamp.midi);
    stamp.midi = fresh;
    stamp.step_count = dm.step_count;
    stamp.steps_per_beat = dm.steps_per_beat;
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

pub fn handleMouse(app: *App, ev: modal_mod.MouseEvent, row: usize, view_rows: usize) void {
    const gutter = gutterWidth(app.drumMachine());
    switch (ev.kind) {
        .scroll_up, .scroll_down => {
            const delta: i32 = if (ev.kind == .scroll_up) -1 else 1;
            if (!ev.alt) {
                if (ev.shift or ev.x < gutter)
                    movePad(app, delta)
                else if (ev.ctrl)
                    jumpBar(app, delta)
                else
                    moveStep(app, delta);
                return;
            }
        },
        else => {},
    }

    // The paint stroke outlives the row checks below - a release that lands
    // on the title, the ruler, or a between-bank rule still has to end it,
    // or the next press keeps painting the state this one left armed. Same
    // rule piano.zig's handleMouse spells out.
    if (ev.kind == .release or ev.kind == .press) app.grid_note_drag = null;
    if (ev.kind == .release) {
        app.drum_paint_state = null;
        return;
    }

    if (row < 2) return; // title / bar ruler rows; see views/drum.zig
    // Row 2 is the visible bank window's first pad, not absolute pad 0 -
    // mirrors views/drum.zig's bankWindowStart/banksShown windowing. A dim
    // rule separates stacked banks, so banks occupy pads_per_bank + 1 rows
    // past the first; the rule rows themselves map to no pad.
    const per_bank = pads_per_bank;
    const rel = row - 2;
    const block = rel / (per_bank + 1);
    const within = rel % (per_bank + 1);
    if (within == per_bank) return; // the rule between stacked banks
    if (block >= banksShown(view_rows)) return;
    const bank_start = bankWindowStart(@intCast(app.drum_cursor[0]), view_rows);
    const pad = bank_start + block * per_bank + within;
    if (pad >= DrumMachine.max_pads) return;

    if (ev.kind == .scroll_up or ev.kind == .scroll_down) {
        const dm = app.drumMachine();
        const cell = step_grid.stepAt(u16, gutter, app.drumCellWidth(), app.drum_step_scroll, dm.step_count, dm.steps_per_beat, app.drum_grid.ticks(), ev.x) orelse return;
        const step = step_grid.cellNote(dm.midi[pad], cell, app.drum_grid.ticks()) orelse return;
        app.drum_cursor = .{ @intCast(pad), step };
        const delta: i32 = if (ev.kind == .scroll_up) 1 else -1;
        history.recordDrum(app, app.drum_track);
        if (ev.ctrl)
            dm.nudgeStepTune(@intCast(pad), step, delta)
        else if (ev.shift)
            dm.nudgeStepVel(@intCast(pad), step, delta)
        else
            dm.nudgeStepMicro(@intCast(pad), step, delta);
        app.dirty = true;
        return;
    }

    switch (ev.kind) {
        .press => {
            // A click elsewhere ends any active velocity-stamp session
            // first - mouse input skips the keyboard-only stamp block in
            // handleKey, so otherwise it stays set and silently
            // reinterprets the next ordinary keystroke as a velocity nudge
            // on whatever step the cursor now sits on.
            app.drum_stamp = false;
            app.drum_cursor[0] = @intCast(pad);
            const dm = app.drumMachine();
            const step = step_grid.stepAt(u16, gutter, app.drumCellWidth(), app.drum_step_scroll, dm.step_count, dm.steps_per_beat, app.drum_grid.ticks(), ev.x) orelse {
                app.drum_paint_state = null;
                return;
            };
            app.drum_cursor[1] = step;
            history.recordDrum(app, app.drum_track);
            app.drum_paint_state = step_grid.beginStroke(app, dm, @intCast(pad), step, app.drum_grid.ticks(), ev);
        },
        .drag => {
            const dm = app.drumMachine();
            const step = step_grid.stepAt(u16, gutter, app.drumCellWidth(), app.drum_step_scroll, dm.step_count, dm.steps_per_beat, app.drum_grid.ticks(), ev.x) orelse return;
            if (app.grid_note_drag) |*drag| return drag.update(dm, @intCast(pad), step, app.drum_grid.ticks());
            const state = app.drum_paint_state orelse return;
            app.drum_cursor = .{ @intCast(pad), step };
            step_grid.paint(dm, @intCast(pad), step, app.drum_grid.ticks(), state);
        },
        else => {},
    }
}
