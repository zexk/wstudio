//! Piano-roll input: note cursor, insert/delete/resize, velocity, yank/paste,
//! loop length, the shared vim grammar (docs/editing-grammar.md), and the
//! Ableton-style clip-link writeback (edits on a linked arrangement clip
//! land in the clip itself). The render half lives in views/piano.zig.

const std = @import("std");
const ws = @import("wstudio");
const modal_mod = ws.input;
const pattern_mod = ws.dsp.pattern;
const midi = ws.midi;
const app_mod = @import("../app.zig");
const App = app_mod.App;
const PianoClip = app_mod.PianoClip;
const history = @import("../history.zig");
const spectrum = @import("fx_editor.zig");
const synth = @import("synth.zig");
const theory = ws.theory;
const step_grid = @import("step_grid.zig");

/// Steps per beat as f64, driven by `App.piano_grid` (`T` toggles it).
fn stepsPerBeatF(app: *App) f64 {
    return @floatFromInt(app.pianoStepsPerBeat());
}

/// Same, as the signed count the step-axis motions are scaled by.
fn stepsPerBeat(app: *App) i32 {
    return @intCast(app.pianoStepsPerBeat());
}

/// Convert a step index to a beat position under the current grid.
fn stepToBeat(app: *App, step: u16) f64 {
    return @as(f64, @floatFromInt(step)) / stepsPerBeatF(app);
}

/// `app.piano_track`'s PatternPlayer, or null if the track index is stale
/// (a deleted track) or the track isn't a melodic instrument - the guard
/// every piano-roll edit/query starts with, used as `orelse return`/
/// `orelse return false` at each call site.
fn currentPatternPlayer(app: *App) ?*pattern_mod.PatternPlayer {
    if (app.piano_track >= app.session.racks.items.len) return null;
    const rack = app.session.racks.items[app.piano_track];
    if (rack.pattern_player == null) return null;
    return &app.session.racks.items[app.piano_track].pattern_player.?;
}

/// Resolve any occupied cell on the cursor row to its note onset. Piano-roll
/// actions should target the visible note body, not require finding its left
/// edge first.
fn noteAtCursor(app: *App, pp: *pattern_mod.PatternPlayer) ?*pattern_mod.Note {
    const cursor_beat = stepToBeat(app, app.piano_cursor_step);
    const note = pp.noteCovering(app.piano_cursor_pitch, cursor_beat) orelse blk: {
        for (pp.notes[0..pp.note_count]) |*candidate| {
            if (candidate.pitch == app.piano_cursor_pitch and
                pattern_mod.clampStep(@round(candidate.start_beat * stepsPerBeatF(app))) == app.piano_cursor_step)
                break :blk candidate.*;
        }
        return null;
    };
    app.piano_cursor_step = pattern_mod.clampStep(@round(note.start_beat * stepsPerBeatF(app)));
    return pp.noteAt(note.pitch, note.start_beat);
}

pub fn switchTo(app: *App, track: u16) void {
    if (track >= app.session.racks.items.len) return;
    switch (app.session.racks.items[track].instrument) {
        .poly_synth, .sampler, .soundfont, .acoustic => {},
        else => {
            app.setStatus("piano roll: melodic tracks only", .{});
            return;
        },
    }
    app.piano_track = track;
    app.piano_chord_last = .{};
    app.piano_cursor_step = 0;
    app.piano_scroll_step = 0;
    // Existing patterns should open on musical content instead of an empty
    // C4 viewport. The earliest note is a stable, useful starting point and
    // leaves genuinely empty patterns at the familiar C4 origin.
    if (app.session.racks.items[track].pattern_player) |*pp| {
        if (pp.note_count > 0) {
            var first = pp.notes[0];
            for (pp.notes[1..pp.note_count]) |note| {
                if (note.start_beat < first.start_beat) first = note;
            }
            app.piano_cursor_step = pattern_mod.clampStep(@round(first.start_beat * stepsPerBeatF(app)));
            app.piano_cursor_pitch = first.pitch;
        }
    }
    // Center the 16-row viewport on the cursor pitch.
    app.piano_scroll_pitch = @intCast(@min(@as(u32, app.piano_cursor_pitch) + 8, 127));
    // A plain open edits the live pattern; the arrangement's editClip re-links after.
    app.piano_clip_link = null;
    app.piano_grab = false;
    app.piano_stamp = false;
    app.piano_visual_edit = false;
    app.view = .piano_roll;
}

pub const PadButton = enum { up, down, left, right, previous, next, chord, stamp_chord, note, stamp_note };

pub fn gamepad(app: *App, button: PadButton) void {
    if (app.view != .piano_roll or app.modal.mode != .normal or app.pending_prefix != null or app.piano_grab or app.piano_stamp) return;
    const pp = currentPatternPlayer(app) orelse return;
    const steps = pattern_mod.clampStep(pp.length_beats * stepsPerBeatF(app));
    switch (button) {
        .left, .right => return moveStep(app, steps, if (button == .left) -1 else 1),
        .up, .down => {
            const delta: i32 = if (button == .up) 1 else -1;
            var pitch = @as(i32, app.piano_cursor_pitch) + delta;
            while (pitch >= 0 and pitch <= 127) : (pitch += delta) {
                if (app.session.project.scale) |scale| if (!scale.contains(@intCast(pitch))) continue;
                app.piano_cursor_pitch = @intCast(pitch);
                break;
            }
            ensureVisible(app);
        },
        .previous, .next => app.piano_chord_quality = app.piano_chord_quality.cycle(if (button == .next) 1 else -1),
        .note, .stamp_note => {
            app.playNote(app.piano_track, app.piano_cursor_pitch, app.now_ns);
            if (button == .stamp_note) stepEnter(app, steps, true);
            return;
        },
        .chord, .stamp_chord => {},
    }
    const chord = cursorChord(app, app.piano_chord_quality, 0);
    for (chord.pitches[0..chord.count]) |pitch| app.playNote(app.piano_track, pitch, app.now_ns);
    app.setStatus("pad {s} {s}", .{ theory.pitchClassName(@intCast(app.piano_cursor_pitch % 12)), app.piano_chord_quality.label() });
    if (button == .stamp_chord) {
        app.modal.count = 0;
        stampChord(app, app.piano_chord_quality, true);
    }
}

fn cursorChord(app: *App, quality: theory.ChordQuality, inversion: u3) theory.Scale.Chord {
    const scale = app.session.project.scale orelse
        theory.Scale{ .root = @intCast(app.piano_cursor_pitch % 12), .kind = .major };
    return scale.chordAt(app.piano_cursor_pitch, quality).inverted(inversion).voiced(app.piano_chord_voicing);
}

pub fn handleKey(app: *App, key: modal_mod.Key) bool {
    const pp = currentPatternPlayer(app) orelse return false;

    const max_step: u16 = pattern_mod.clampStep(pp.length_beats * stepsPerBeatF(app));

    // Visual mode: a step-range selection, bounded on the pitch axis by `v`
    // (blockwise) or spanning every pitch under `V` (linewise). Motions and
    // range y/d/p live in handleVisual; everything else is swallowed so a
    // stray keypress can't jump views mid-selection.
    if (app.modal.mode == .visual) return handleVisual(app, key, pp, max_step);

    // zig fmt: off
    // Operator-pending: d/y + time motion, shared grammar
    // (docs/editing-grammar.md). Line tier is per-pitch here: dd clears
    // just the cursor pitch's row; yy stays the whole-pattern yank.
    if (app.piano_op_pending) |op| {
        app.piano_op_pending = null;
        switch (key) {
            .escape => { app.piano_visual_anchor = null; app.setStatus("cancelled", .{}); return true; },
            .char => |c| switch (c) {
                '0' => {
                    if (app.modal.count > 0) { app.piano_op_pending = op; return false; }
                    app.piano_cursor_step = 0;
                    ensureVisible(app);
                    finishOperator(app, pp, op);
                    return true;
                },
                '1'...'9' => { app.piano_op_pending = op; return false; },
                'd', 'y' => {
                    if (c == op) {
                        if (op == 'd') clearPitchRow(app) else yank(app);
                    } else app.setStatus("cancelled", .{});
                    return true;
                },
                'h' => { moveStep(app, max_step, -app.takeCount()); finishOperator(app, pp, op); return true; },
                'l' => { moveStep(app, max_step, app.takeCount()); finishOperator(app, pp, op); return true; },
                'H' => { moveStep(app, max_step, -stepsPerBeat(app) * app.takeCount()); finishOperator(app, pp, op); return true; },
                'L' => { moveStep(app, max_step, stepsPerBeat(app) * app.takeCount()); finishOperator(app, pp, op); return true; },
                'g' => { app.piano_cursor_step = 0; ensureVisible(app); finishOperator(app, pp, op); return true; },
                'G' => {
                    if (max_step > 0) app.piano_cursor_step = max_step - 1;
                    ensureVisible(app);
                    finishOperator(app, pp, op);
                    return true;
                },
                // dw/yw act on exactly the beat(s) from the cursor through
                // the end of the nth beat forward - not through w's raw
                // landing step (the *next* beat's first step), which would
                // bleed one step into it. Mirrors vim's own dw: the motion
                // still lands past the boundary for plain navigation, but
                // an operator stops just short of it.
                'w' => { operatorBarForward(app, max_step, app.takeCount()); finishOperator(app, pp, op); return true; },
                // db/yb act on the beat(s) from the start of the nth beat
                // back through the original cursor (inclusive) - the
                // anchor already holds that original position.
                'b' => { operatorBarBackward(app, max_step, app.takeCount()); finishOperator(app, pp, op); return true; },
                else => { app.piano_visual_anchor = null; app.setStatus("cancelled", .{}); return true; },
            },
            else => { app.piano_visual_anchor = null; app.setStatus("cancelled", .{}); return true; },
        }
    }

    // Multi-key prefixes (docs/editing-grammar.md): `g`, `z`, and `c` armed
    // below drain on the next key (gg = loop start, gG = last step, zg =
    // finer grid, zG = coarser, cc = stamp chord, co/cO = quality cycle,
    // cr/cR = voicing cycle). An unknown pair falls through, so a prefix
    // never eats a key it doesn't own.
    if (app.takePrefix(key)) |p| switch (p) {
        'g' => switch (key.char) {
            'g' => { app.piano_cursor_step = 0; ensureVisible(app); return true; },
            'G' => {
                if (max_step > 0) app.piano_cursor_step = max_step - 1;
                ensureVisible(app);
                return true;
            },
            else => {},
        },
        'z' => switch (key.char) {
            'g' => { zoom(app, 1); return true; },
            'G' => { zoom(app, -1); return true; },
            else => {},
        },
        'c' => switch (key.char) {
            'c' => {
                // Restore the count the arming key stashed: `2cc` is the
                // second inversion, exactly the old `2c`.
                app.modal.count = app.pending_prefix_count;
                stampChord(app, app.piano_chord_quality, true);
                return true;
            },
            'o' => { cycleChordQuality(app, 1); return true; },
            'O' => { cycleChordQuality(app, -1); return true; },
            'r' => { cycleChordVoicing(app, 1); return true; },
            'R' => { cycleChordVoicing(app, -1); return true; },
            '2' => { stampChordAs(app, .sus2); return true; },
            '3' => { stampChordAs(app, .triad); return true; },
            '4' => { stampChordAs(app, .sus4); return true; },
            '6' => { stampChordAs(app, .sixth); return true; },
            '7' => { stampChordAs(app, .seventh); return true; },
            '9' => { stampChordAs(app, .ninth); return true; },
            'a' => { stampChordAs(app, .add9); return true; },
            'd' => { stampChordAs(app, .dim); return true; },
            '+' => { stampChordAs(app, .aug); return true; },
            else => {},
        },
        else => {},
    };

    // Note-grab mode: M holds the note under the cursor and h/l/j/k drag it,
    // while Y leaves a clone at the source when the grab drops.
    // J/K an octave at a time (the cursor follows). esc or M drop it; any
    // other key drops it first and is then handled normally below.
    if (app.piano_grab) {
        switch (key) {
            .escape => { dropGrab(app); app.setStatus("note dropped", .{}); return true; },
            .char => |c| switch (c) {
                'h' => { dragNote(app, pp, max_step, -1, 0); return true; },
                'l' => { dragNote(app, pp, max_step, 1, 0); return true; },
                'H' => { dragNote(app, pp, max_step, -stepsPerBeat(app), 0); return true; },
                'L' => { dragNote(app, pp, max_step, stepsPerBeat(app), 0); return true; },
                'j' => { dragNote(app, pp, max_step, 0, -1); return true; },
                'k' => { dragNote(app, pp, max_step, 0, 1); return true; },
                'J' => { dragNote(app, pp, max_step, 0, -12); return true; },
                'K' => { dragNote(app, pp, max_step, 0, 12); return true; },
                'M', 'Y' => { dropGrab(app); app.setStatus("note dropped", .{}); return true; },
                else => dropGrab(app),
            },
            else => dropGrab(app),
        }
    }

    // Note-stamp mode: a HELD enter on an empty cell inserts a note and
    // live-shapes it for as long as the key stays down - j/k drag its pitch
    // (J/K an octave, cursor follows, via the same dragNote), h/l resize its
    // length (via the same resizeOrLen `[`/`]` already use). Releasing enter drops it
    // (`.enter_release`, from frontends that can see key-up: the GUI and
    // kitty-protocol terminals), so a quick tap is just a plain stamp with
    // no lingering mode. Legacy terminals never send the release, so
    // enter/esc still drop explicitly and any other key drops first and is
    // then handled normally below - navigation is never held hostage.
    if (app.piano_stamp) {
        switch (key) {
            .escape => { dropStamp(app); app.setStatus("note dropped", .{}); return true; },
            .enter => { dropStamp(app); app.setStatus("note dropped", .{}); return true; },
            .enter_release => { dropStamp(app); app.setStatus("note dropped", .{}); return true; },
            .char => |c| switch (c) {
                'j' => { dragNote(app, pp, max_step, 0, -1); return true; },
                'k' => { dragNote(app, pp, max_step, 0, 1); return true; },
                'J' => { dragNote(app, pp, max_step, 0, -12); return true; },
                'K' => { dragNote(app, pp, max_step, 0, 12); return true; },
                'h' => { resizeOrLen(app, -1.0 / stepsPerBeatF(app)); return true; },
                'l' => { resizeOrLen(app, 1.0 / stepsPerBeatF(app)); return true; },
                'H' => { resizeOrLen(app, -1.0); return true; },
                'L' => { resizeOrLen(app, 1.0); return true; },
                else => dropStamp(app),
            },
            else => dropStamp(app),
        }
    }

    switch (key) {
        .escape => { app.view = .tracks; return true; },
        // enter toggles the note; a fresh insert starts a stamp session
        // (see above); space falls through to transport play/pause.
        .enter => { toggleOrStamp(app, pp); return true; },
        .ctrl_r => { history.doRedo(app); return true; },
        .char => |c| switch (c) {
            // 'i' falls through to modal.handle below, which enters insert
            // mode - App.handleKey then stops routing keys through this
            // switch at all (see the piano_roll case) so the piano-keyboard
            // layout owns h/j/k/l instead of roll navigation. That's what
            // makes recordNote below reachable: play a take while the
            // transport rolls and it's written into the pattern, quantized
            // to the same grid as every other roll edit.
            // fine move by one step; shift (HL) jumps one beat.
            // All motions take a vim count prefix (3l, 12h, …).
            'h' => { moveStep(app, max_step, -app.takeCount()); return true; },
            'l' => { moveStep(app, max_step, app.takeCount()); return true; },
            'H' => { moveStep(app, max_step, -stepsPerBeat(app) * app.takeCount()); return true; },
            'L' => { moveStep(app, max_step, stepsPerBeat(app) * app.takeCount()); return true; },
            'j' => { movePitch(app, -app.takeCount()); return true; },
            'k' => { movePitch(app, app.takeCount()); return true; },
            // J/K jump an octave (mirrors h/l → H/L coarse-move pattern).
            'J' => { movePitch(app, -12 * app.takeCount()); return true; },
            'K' => { movePitch(app, 12 * app.takeCount()); return true; },
            '0' => {
                if (app.modal.count > 0) return false;
                app.piano_cursor_step = 0;
                ensureVisible(app);
                return true;
            },
            // g/G are a two-key pair (gg = loop start, gG = last step):
            // 'g' arms the prefix, the follow-up key drains it above.
            'g' => { _ = app.armPrefix('g'); return true; },
            // w/b: vim's word motion, one tier up from h/l's step ("char")
            // granularity - jump to the start of the next/current-or-
            // previous beat (matches the drum grid's own w/b granularity).
            'w' => { jumpBar(app, max_step, app.takeCount()); return true; },
            'b' => { jumpBar(app, max_step, -app.takeCount()); return true; },
            // M grabs the note under the cursor for dragging (see above).
            'M' => {
                if (noteAtCursor(app, pp) == null) {
                    app.setStatus("no note under cursor", .{});
                    return true;
                }
                // One grab = one undo entry, however far the drag goes.
                history.push(app, history.captureMelodic(app, app.piano_track));
                app.piano_clone_source = null;
                app.piano_grab = true;
                app.piano_grab_delta = .{};
                app.setStatus("moving note - h/l step, H/L beat, j/k pitch, J/K octave", .{});
                return true;
            },
            // Y is FL's shift-drag for keyboard: move the held note, then
            // leave its source copy behind when the grab drops.
            'Y' => {
                if (noteAtCursor(app, pp) == null) {
                    app.setStatus("no note under cursor", .{});
                    return true;
                }
                history.push(app, history.captureMelodic(app, app.piano_track));
                app.piano_clone_source = .{ .pitch = app.piano_cursor_pitch, .step = app.piano_cursor_step };
                app.piano_grab = true;
                app.piano_grab_delta = .{};
                app.setStatus("cloning note - h/l step, H/L beat, j/k pitch, J/K octave", .{});
                return true;
            },
            // </> nudge the selected per-note field (count-scaled); f/F pick
            // which one - see NoteField and `app.piano_note_field`.
            '<' => { nudgeSelected(app, -1); return true; },
            '>' => { nudgeSelected(app, 1); return true; },
            ';' => { nudgeNoteMicro(app, -app.takeCount()); return true; },
            '\'' => { nudgeNoteMicro(app, app.takeCount()); return true; },
            'f' => { cycleNoteField(app, 1); return true; },
            'F' => { cycleNoteField(app, -1); return true; },
            '.' => { repeatLastEdit(app, pp, max_step); return true; },
            // c is the chord prefix: cc stamps at the current quality
            // (count inverts, 2cc = 2nd inversion), co/cO cycle the quality,
            // cr/cR the voicing (all re-stamped in place). C stays the
            // instant 7th, seeding the quality cycle.
            'c' => { _ = app.armPrefix('c'); return true; },
            'C' => { app.piano_chord_quality = .seventh; stampChord(app, .seventh, true); return true; },
            'y' => { armOperator(app, 'y'); return true; },
            // p/P both paste the most recent yank (no linewise before/after
            // distinction): after yy a whole-pattern replace, after a
            // visual/operator range yank the range lands at the cursor step.
            // A count tiles a range paste back-to-back (3p = three copies
            // in a row); the whole-pattern paste is a wholesale replace,
            // so a count adds nothing there and is ignored.
            'p', 'P' => {
                if (app.piano_last_yank == .range) pasteSelection(app, pp, @intCast(app.takeCount())) else paste(app);
                return true;
            },
            // v: blockwise - a (pitch, step) rectangle, one pitch tall until
            // j/k grow it, so a single voice out of a chord is selectable.
            // V: linewise - the step range across every pitch, which is what
            // visual mode did unconditionally before the pitch axis existed.
            // See step_grid.rowRange; the drum and slicer grids split the
            // same way.
            'v' => { enterVisual(app, true); return true; },
            'V' => { enterVisual(app, false); return true; },
            's' => { spectrum.switchToTrack(app, app.piano_track); return true; },
            // Step entry: n places a note and advances by its length; N leaves
            // a rest of the same size. Enter remains the stationary toggle.
            'n' => { stepEnter(app, max_step, true); return true; },
            'N' => { stepEnter(app, max_step, false); return true; },
            // x: vim's char-delete - the note under the cursor, instantly,
            // no operator needed (the "char" tier of the note/beat/pattern
            // hierarchy; see the operator-pending block above).
            'x' => { deleteNote(app); return true; },
            // d is an operator (see armOperator) - dd clears the cursor
            // pitch's row, d + a motion (h/l/H/L/g/G/w/b) clears the range
            // it covers.
            'd' => { armOperator(app, 'd'); return true; },
            'a' => {
                app.playNote(app.piano_track, app.piano_cursor_pitch, app.now_ns);
                var nbuf: [5]u8 = undefined;
                app.setStatus("preview: {s}", .{midi.noteName(app.piano_cursor_pitch, &nbuf)});
                return true;
            },
            'e' => {
                // Jump to the instrument editor for this track (synth, sampler, or soundfont).
                switch (app.session.racks.items[app.piano_track].instrument) {
                    .sampler => {
                        app.sampler_target = .{ .sampler = app.piano_track };
                        app.sampler_param = 0;
                        app.sampler_return = .tracks;
                        app.view = .sampler_editor;
                    },
                    .soundfont, .acoustic => {
                        app.soundfont_track = app.piano_track;
                        app.soundfont_param = 0;
                        app.view = .soundfont_editor;
                    },
                    else => {
                        app.synth_track = app.piano_track;
                        app.synth_cursor = 0;
                        app.synth_subview = .main;
                        synth.updateScroll(app);
                        app.view = .synth_editor;
                    },
                }
                return true;
            },
            // [/] resize the note under the cursor if one starts here;
            // otherwise they set the default length for newly placed notes.
            // Count-scaled, like </>.
            '[' => { resizeOrLen(app, -1.0 / stepsPerBeatF(app) * @as(f64, @floatFromInt(app.takeCount()))); return true; },
            ']' => { resizeOrLen(app, 1.0 / stepsPerBeatF(app) * @as(f64, @floatFromInt(app.takeCount()))); return true; },
            '+' => {
                const bar: f64 = app.session.project.quarterBeatsPerBar();
                history.push(app, history.captureMelodic(app, app.piano_track));
                pp.length_beats += bar;
                app.setStatus("loop: {d:.0} beats", .{pp.length_beats});
                syncLinkedClip(app);
                return true;
            },
            '-' => {
                const bar: f64 = app.session.project.quarterBeatsPerBar();
                history.push(app, history.captureMelodic(app, app.piano_track));
                pp.length_beats = @max(bar, pp.length_beats - bar);
                app.setStatus("loop: {d:.0} beats", .{pp.length_beats});
                syncLinkedClip(app);
                return true;
            },
            'u' => { history.doUndo(app); return true; },
            'U' => { history.doRedo(app); return true; },
            'T' => { toggleGrid(app); return true; },
            // z/Z are a two-key pair (zg = finer grid, zG = coarser): 'z'
            // arms the prefix, the follow-up key drains it above.
            'z' => { _ = app.armPrefix('z'); return true; },
            else => return false,
        },
        else => return false,
    }
}

/// Move note onset by fixed 1/128-note ticks, independent of visible grid.
fn nudgeNoteMicro(app: *App, ticks: i32) void {
    const pp = currentPatternPlayer(app) orelse return;
    const note = noteAtCursor(app, pp) orelse {
        app.setStatus("no note under cursor", .{});
        return;
    };
    const tick_beat = 1.0 / @as(f64, ws.time_grid.ticks_per_beat);
    const wanted = std.math.clamp(note.start_beat + @as(f64, @floatFromInt(ticks)) * tick_beat, 0.0, @max(0.0, pp.length_beats - tick_beat));
    if (@abs(wanted - note.start_beat) < 1e-9) return;
    if (pp.noteAt(note.pitch, wanted) != null) {
        app.setStatus("note already at target", .{});
        return;
    }
    const moved = note.*;
    history.push(app, history.captureMelodic(app, app.piano_track));
    pp.removeNote(moved.pitch, moved.start_beat);
    var replacement = moved;
    replacement.start_beat = wanted;
    if (!pp.tryAddNote(replacement)) return;
    app.piano_cursor_step = pattern_mod.clampStep(@round(wanted * stepsPerBeatF(app)));
    app.setStatus("note offset: {d:.3} beats", .{wanted - stepToBeat(app, app.piano_cursor_step)});
    syncLinkedClip(app);
}
// zig fmt: on

/// Drag the grabbed note by `dstep` steps / `dpitch` semitones, cursor in
/// tow, and write the edit through to a linked clip. Ends the grab if the
/// note vanished from under the cursor (shouldn't happen - belt and braces).
/// Accumulates the session's total offset in `piano_grab_delta` so `.` can
/// repeat the whole drag (as one transformation) once it's dropped.
fn dragNote(app: *App, pp: *pattern_mod.PatternPlayer, max_step: u16, dstep: i32, dpitch: i32) void {
    const start_beat = stepToBeat(app, app.piano_cursor_step);
    const n = pp.noteAt(app.piano_cursor_pitch, start_beat) orelse {
        app.piano_grab = false;
        app.setStatus("no note under cursor", .{});
        return;
    };
    const top = @max(@as(i32, max_step) - 1, 0);
    const new_step: u16 = @intCast(std.math.clamp(@as(i32, app.piano_cursor_step) + dstep, 0, top));
    const new_pitch: u7 = @intCast(std.math.clamp(@as(i32, app.piano_cursor_pitch) + dpitch, 0, 127));
    n.start_beat = stepToBeat(app, new_step);
    n.pitch = new_pitch;
    // Every pitch shift of a held note (stamp draw or M grab) previews the
    // pitch being drawn - one preview per shift, so a J/K octave jump stays
    // a single note. Unconditional, unlike the cursor's own `:audition`
    // opt-in: this is a note being placed, not the cursor passing over one.
    if (new_pitch != app.piano_cursor_pitch) app.playNote(app.piano_track, new_pitch, app.now_ns);
    app.piano_cursor_step = new_step;
    app.piano_cursor_pitch = new_pitch;
    app.piano_grab_delta.dstep += dstep;
    app.piano_grab_delta.dpitch += dpitch;
    ensureVisible(app);
    var nbuf: [5]u8 = undefined;
    app.setStatus("moving {s} @ step {d}", .{ midi.noteName(new_pitch, &nbuf), new_step + 1 });
    syncLinkedClip(app);
}

/// Drop the grabbed note, committing the session's total offset as the
/// repeatable edit if the note actually moved.
fn dropGrab(app: *App) void {
    app.piano_grab = false;
    defer app.piano_clone_source = null;
    if (app.piano_clone_source) |src| {
        _ = cloneNoteBack(app, src.pitch, src.step, app.piano_cursor_pitch, app.piano_cursor_step);
    }
    if (app.piano_grab_delta.dstep != 0 or app.piano_grab_delta.dpitch != 0) {
        app.last_edit = .{ .piano_drag = .{
            .dstep = app.piano_grab_delta.dstep,
            .dpitch = app.piano_grab_delta.dpitch,
        } };
    }
}

/// `.` after a drag: move whichever note sits under the CURRENT cursor by
/// the same (dstep, dpitch) offset the last drag ended with.
fn repeatDrag(app: *App, pp: *pattern_mod.PatternPlayer, max_step: u16, dstep: i32, dpitch: i32) void {
    const n = noteAtCursor(app, pp) orelse {
        app.setStatus("no note under cursor to repeat the move on", .{});
        return;
    };
    history.push(app, history.captureMelodic(app, app.piano_track));
    const top = @max(@as(i32, max_step) - 1, 0);
    const new_step: u16 = @intCast(std.math.clamp(@as(i32, app.piano_cursor_step) + dstep, 0, top));
    const new_pitch: u7 = @intCast(std.math.clamp(@as(i32, app.piano_cursor_pitch) + dpitch, 0, 127));
    n.start_beat = stepToBeat(app, new_step);
    n.pitch = new_pitch;
    app.piano_cursor_step = new_step;
    app.piano_cursor_pitch = new_pitch;
    ensureVisible(app);
    syncLinkedClip(app);
    app.setStatus("repeated move", .{});
}

/// `.`: replay the last compound edit (nudge, resize, drag, or a visual
/// range delete/paste) at the current cursor. No-op ("nothing to repeat")
/// if the last edit came from a different editor or there wasn't one.
fn repeatLastEdit(app: *App, pp: *pattern_mod.PatternPlayer, max_step: u16) void {
    switch (app.last_edit) {
        .piano_nudge_note_field => |v| nudgeNoteField(app, v.field, v.delta),
        .piano_resize => |v| resizeOrLen(app, v.delta),
        .piano_drag => |v| repeatDrag(app, pp, max_step, v.dstep, v.dpitch),
        .piano_range_delete => |v| {
            const hi: u16 = @min(max_step -| 1, app.piano_cursor_step +| (v.width -| 1));
            app.piano_visual_anchor = hi;
            deleteSelection(app, pp);
        },
        .piano_range_paste => pasteSelection(app, pp, 1),
        else => app.setStatus("nothing to repeat", .{}),
    }
}

/// Move the step cursor by `delta` steps, clamped to the loop.
fn moveStep(app: *App, max_step: u16, delta: i32) void {
    const top = @max(@as(i64, max_step) - 1, 0);
    app.piano_cursor_step = @intCast(ws.input.clampDelta(app.piano_cursor_step, delta, top));
    ensureVisible(app);
}

/// Move the pitch cursor by `delta` semitones, clamped to the MIDI range.
/// Under `:audition` the new pitch is previewed, exactly as the `a` key
/// does it - every pitch motion in the roll (normal, visual, scroll wheel)
/// routes through here, so one call covers them all.
fn movePitch(app: *App, delta: i32) void {
    const before = app.piano_cursor_pitch;
    app.piano_cursor_pitch = @intCast(ws.input.clampDelta(app.piano_cursor_pitch, delta, 127));
    ensureVisible(app);
    if (app.piano_audition and app.piano_cursor_pitch != before) {
        app.playNote(app.piano_track, app.piano_cursor_pitch, app.now_ns);
    }
}

/// `T`: toggle the piano-roll grid between straight sixteenths (4 steps/
/// beat) and sixteenth-note triplets (6 steps/beat). Rescales the cursor
/// step by its beat position so the view stays put on the same instant
/// rather than jumping to an unrelated step index, and resets the default
/// note length to one step of the new grid. Not undoable - a display/
/// editing-grid setting, not song content (mirrors `piano_scale`).
fn toggleGrid(app: *App) void {
    const old_beat = stepToBeat(app, app.piano_cursor_step);
    app.piano_grid = if (app.piano_grid == .straight) .triplet else .straight;
    app.piano_cursor_step = pattern_mod.clampStep(@round(old_beat * stepsPerBeatF(app)));
    app.piano_note_len = 1.0 / stepsPerBeatF(app);
    ensureVisible(app);
    app.setStatus("grid: {s}", .{if (app.piano_grid == .triplet) "triplet (6/beat)" else "straight (4/beat)"});
}

/// `z`/`Z`: enlarge/compact horizontal cells without moving step indices.
fn zoom(app: *App, delta: i8) void {
    const old_beat = stepToBeat(app, app.piano_cursor_step);
    app.piano_grid = .straight;
    app.piano_division = if (delta > 0) app.piano_division.finer() else app.piano_division.coarser();
    app.piano_cursor_step = pattern_mod.clampStep(@round(old_beat * stepsPerBeatF(app)));
    app.piano_note_len = 1.0 / stepsPerBeatF(app);
    ensureVisible(app);
    app.setStatus("grid: {s}", .{app.piano_division.label()});
}

// zig fmt: off
fn ensureVisible(app: *App) void {
    // Compact packs 3x the steps into the same screen width, so widen the
    // autoscroll window to match (both are rough approximations, independent
    // of the real terminal width like the pre-existing `16` was).
    const vis_cols: u16 = 16;
    const vis_rows: u8  = 16;
    // horizontal
    if (app.piano_cursor_step < app.piano_scroll_step) {
        app.piano_scroll_step = app.piano_cursor_step;
    }
    if (app.piano_cursor_step >= app.piano_scroll_step + vis_cols) {
        app.piano_scroll_step = app.piano_cursor_step - vis_cols + 1;
    }
    followPitch(app, vis_rows);
}
// zig fmt: on

/// Vertical cursor-follow for the pitch window: keeps `piano_scroll_pitch`
/// (the pitch of the top row) covering the cursor across a window
/// `visible_rows` tall. Shared with the GUI roll, which sizes its window
/// from the panel height instead of the terminal's row budget - both
/// frontends scroll the one field rather than each keeping their own.
pub fn followPitch(app: *App, visible_rows: u8) void {
    const rows: i32 = @max(1, @as(i32, visible_rows));
    const top: i32 = app.piano_scroll_pitch;
    const cur: i32 = app.piano_cursor_pitch;
    if (cur > top) app.piano_scroll_pitch = @intCast(cur);
    if (cur < top - rows + 1) app.piano_scroll_pitch = @intCast(@min(127, cur + rows - 1));
}

/// Toggle the note at the cursor: remove it if one starts here on this pitch,
/// otherwise add one with the current note length and start a live-shaping
/// stamp session (see the `piano_stamp` block in handleKey) so a drawing
/// pass can shape each note right after placing it instead of coming back
/// later. Mirrors the drum grid's enter-to-toggle so both grid editors
/// share the same place/erase gesture.
fn toggleOrStamp(app: *App, pp: *pattern_mod.PatternPlayer) void {
    const start_beat = stepToBeat(app, app.piano_cursor_step);
    if (pp.noteStartsAt(app.piano_cursor_pitch, start_beat)) {
        deleteNote(app);
        return;
    }
    insertNote(app);
    app.playNote(app.piano_track, app.piano_cursor_pitch, app.now_ns);
    app.piano_stamp = true;
    app.piano_grab_delta = .{};
    app.setStatus("stamping - j/k pitch, J/K octave, h/l step, H/L beat", .{});
}

/// Drop a live-shaping stamp session, recording its accumulated pitch drag
/// (if any) as the repeatable edit - shares `piano_grab`'s own delta/
/// last_edit bookkeeping since stamp's j/k reuses `dragNote` verbatim.
fn dropStamp(app: *App) void {
    app.piano_stamp = false;
    dropGrab(app);
}

/// `cc`: stamp a chord rooted at the cursor pitch, using the active
/// `:scale` to harmonize it correctly (e.g. `cc` on the 2nd degree of C
/// major stacks D-F-A). With no scale set, defaults to a plain major shape
/// rooted at the cursor note. A count prefix inverts: `1cc` first inversion,
/// `2cc` second (clamped to the chord's voice count, see `Chord.inverted`);
/// a bare `cc` is root position, which is why this reads `modal.count` raw
/// instead of `takeCount`'s default-to-1. A single-key edit - like insert/
/// toggle/delete - so it's not part of `.` repeat; press it again at a new
/// cursor.
///
/// `cc` stamps `app.piano_chord_quality` (a triad until changed); the
/// single-key `C` always stamps `.seventh` and also sets the quality,
/// matching the tool's long-standing "c/C = triad/7th" shortcut. `co`/`cO`
/// (see `cycleChordQuality`) and `cr`/`cR` (see `cycleChordVoicing`) cycle
/// the quality/voicing and re-stamp in place - `cleanup_previous` tells
/// this call to also clear out whatever the previous stamp at this same
/// beat left behind, so cycling doesn't pile up orphaned voices.
fn stampChord(app: *App, quality: theory.ChordQuality, cleanup_previous: bool) void {
    const pp = currentPatternPlayer(app) orelse return;
    const inversion: u3 = @intCast(@min(app.modal.count, 7));
    _ = app.takeCount();
    const chord = cursorChord(app, quality, inversion);
    const start_beat = stepToBeat(app, app.piano_cursor_step);

    const last = app.piano_chord_last;
    const reuse_last = cleanup_previous and last.beat == start_beat;

    var replacing: u16 = 0;
    for (chord.pitches[0..chord.count]) |pitch| {
        if (pp.noteStartsAt(pitch, start_beat)) replacing += 1;
    }
    var removing: u16 = 0;
    if (reuse_last) {
        for (last.pitches[0..last.count]) |old| {
            if (std.mem.indexOfScalar(u7, chord.pitches[0..chord.count], old) == null and pp.noteStartsAt(old, start_beat)) {
                removing += 1;
            }
        }
    }
    if (pp.note_count - replacing - removing + chord.count > pattern_mod.max_notes) {
        app.setStatus("pattern full ({d} notes max)", .{pattern_mod.max_notes});
        return;
    }
    history.push(app, history.captureMelodic(app, app.piano_track));
    if (reuse_last) {
        for (last.pitches[0..last.count]) |old| {
            if (std.mem.indexOfScalar(u7, chord.pitches[0..chord.count], old) == null) pp.removeNote(old, start_beat);
        }
    }
    for (chord.pitches[0..chord.count]) |pitch| {
        pp.removeNote(pitch, start_beat);
        _ = pp.tryAddNote(.{ .pitch = pitch, .start_beat = start_beat, .duration_beat = app.piano_note_len });
    }
    app.piano_chord_last = .{ .beat = start_beat, .pitches = chord.pitches, .count = chord.count };
    if (inversion == 0) {
        app.setStatus("chord: {s} ({s}), {d} notes", .{ quality.label(), app.piano_chord_voicing.label(), chord.count });
    } else {
        app.setStatus("chord: {s} ({s}), {d} notes, inversion {d}", .{
            quality.label(), app.piano_chord_voicing.label(), chord.count, @min(inversion, chord.count - 1),
        });
    }
    syncLinkedClip(app);
}

/// `co`/`cO`: cycle `app.piano_chord_quality` forward/back through
/// `theory.ChordQuality` and re-stamp at the cursor - auditions every shape
/// in place without re-picking notes. See `stampChord`'s `cleanup_previous`.
fn cycleChordQuality(app: *App, delta: i32) void {
    app.piano_chord_quality = app.piano_chord_quality.cycle(delta);
    stampChord(app, app.piano_chord_quality, true);
}

fn stampChordAs(app: *App, quality: theory.ChordQuality) void {
    app.piano_chord_quality = quality;
    app.modal.count = app.pending_prefix_count;
    stampChord(app, quality, true);
}

/// `cr`/`cR`: cycle `app.piano_chord_voicing` (closed/drop2/open) and
/// re-stamp the current quality wider or tighter in place.
fn cycleChordVoicing(app: *App, delta: i32) void {
    app.piano_chord_voicing = app.piano_chord_voicing.cycle(delta);
    stampChord(app, app.piano_chord_quality, true);
}

/// Live recording: called from `App.applyAction`'s `.note` handler whenever
/// insert mode plays a note on `app.piano_track`. Only writes something if
/// the transport is actually rolling - a stopped transport has no playhead
/// to quantize against, so insert mode is pure audition in that case, same
/// as everywhere else it's used. Quantizes to the playhead's current 16th
/// step (the same grid `insertNote`/step-edit use) and skips a step that
/// already has a note starting on this pitch rather than stacking a
/// duplicate. Cursor follows the recorded note so the roll shows where the
/// take is landing in real time.
pub fn recordNote(app: *App, pitch: u7, velocity: f32) void {
    const pp = currentPatternPlayer(app) orelse return;
    const snap = app.session.engine.uiSnapshot();
    if (!snap.playing or !app.recordingPositionAllowed(snap.position_frames)) return;
    // Through the tempo map, not the base tempo: a tempo point past the
    // playhead is exactly where a fixed frames-per-beat starts lying.
    const raw_beats: f64 = app.session.project.beatAtFrames(snap.position_frames);
    const step: u16 = pattern_mod.clampStep(@mod(raw_beats, pp.length_beats) * stepsPerBeatF(app));
    const start_beat = stepToBeat(app, step);
    if (pp.noteStartsAt(pitch, start_beat)) return;
    var before = history.captureMelodic(app, app.piano_track);
    if (!pp.tryAddNote(.{ .pitch = pitch, .start_beat = start_beat, .duration_beat = app.piano_note_len, .velocity = velocity })) {
        if (before) |*entry| entry.deinit(app.allocator);
        app.setStatus("pattern full ({d} notes max)", .{pattern_mod.max_notes});
        return;
    }
    history.push(app, before);
    app.piano_cursor_step = step;
    app.piano_cursor_pitch = pitch;
    ensureVisible(app);
    syncLinkedClip(app);
}

fn insertNote(app: *App) void {
    insertNoteWithLength(app, app.piano_note_len);
}

fn insertNoteWithLength(app: *App, duration_beat: f64) void {
    const pp = currentPatternPlayer(app) orelse return;
    const start_beat = stepToBeat(app, app.piano_cursor_step);
    // Don't insert if a note already starts here on this pitch
    if (pp.noteStartsAt(app.piano_cursor_pitch, start_beat)) return;
    var before = history.captureMelodic(app, app.piano_track);
    if (!pp.tryAddNote(.{
        .pitch = app.piano_cursor_pitch,
        .start_beat = start_beat,
        .duration_beat = duration_beat,
    })) {
        if (before) |*entry| entry.deinit(app.allocator);
        app.setStatus("pattern full ({d} notes max)", .{pattern_mod.max_notes});
        return;
    }
    history.push(app, before);
    var nbuf: [5]u8 = undefined;
    app.setStatus("added {s}", .{midi.noteName(app.piano_cursor_pitch, &nbuf)});
    syncLinkedClip(app);
}

/// `n`/`N`: enter a note or rest, then advance by the current default note
/// length. This makes a monophonic line a single-key workflow while Enter
/// remains available for stationary toggles and chord construction.
fn stepEnter(app: *App, max_step: u16, place_note: bool) void {
    if (place_note) insertNote(app);
    const advance: i32 = @max(1, @as(i32, @intFromFloat(@round(app.piano_note_len * stepsPerBeatF(app)))));
    moveStep(app, max_step, advance);
    if (!place_note) {
        app.setStatus("rest: advanced {d} step{s}", .{ advance, if (advance == 1) "" else "s" });
    }
}

/// Resize the note starting under the cursor by `delta` beats (clamped to
/// the loop length), or - if no note starts here - change the default length
/// applied to newly placed notes.
fn resizeOrLen(app: *App, delta: f64) void {
    const pp = currentPatternPlayer(app) orelse return;
    app.last_edit = .{ .piano_resize = .{ .delta = delta } };
    if (noteAtCursor(app, pp)) |n| {
        history.push(app, history.captureMelodic(app, app.piano_track));
        n.duration_beat = std.math.clamp(n.duration_beat + delta, 1.0 / stepsPerBeatF(app), pp.length_beats);
        app.setStatus("note len: {d:.2} beats", .{n.duration_beat});
        syncLinkedClip(app);
    } else {
        app.piano_note_len = std.math.clamp(app.piano_note_len + delta, 1.0 / stepsPerBeatF(app), pp.length_beats);
        app.setStatus("default len: {d:.2} beats", .{app.piano_note_len});
    }
}

/// GUI drag adapter: move one note through the same history, cursor, status,
/// and linked-clip path as keyboard grab mode.
pub fn moveNoteTo(app: *App, source_pitch: u7, source_step: u16, target_pitch: u7, target_step: u16) bool {
    const pp = currentPatternPlayer(app) orelse return false;
    const max_step: u16 = pattern_mod.clampStep(pp.length_beats * stepsPerBeatF(app));
    app.piano_cursor_pitch = source_pitch;
    app.piano_cursor_step = source_step;
    if (pp.noteAt(source_pitch, stepToBeat(app, source_step)) == null) return false;
    const dstep = @as(i32, target_step) - @as(i32, source_step);
    const dpitch = @as(i32, target_pitch) - @as(i32, source_pitch);
    if (dstep == 0 and dpitch == 0) return false;
    history.push(app, history.captureMelodic(app, app.piano_track));
    app.piano_grab = true;
    app.piano_grab_delta = .{};
    dragNote(app, pp, max_step, dstep, dpitch);
    dropGrab(app);
    return true;
}

/// GUI resize adapter: set a note's grid length with one undo entry and the
/// same linked-clip writeback used by `[` and `]`.
pub fn resizeNoteSteps(app: *App, pitch: u7, start_step: u16, duration_steps: u16) bool {
    const pp = currentPatternPlayer(app) orelse return false;
    app.piano_cursor_pitch = pitch;
    app.piano_cursor_step = start_step;
    const note = pp.noteAt(pitch, stepToBeat(app, start_step)) orelse return false;
    const wanted = @as(f64, @floatFromInt(@max(duration_steps, 1))) / stepsPerBeatF(app);
    const delta = wanted - note.duration_beat;
    if (@abs(delta) < 1e-9) return false;
    resizeOrLen(app, delta);
    return true;
}

/// GUI left-edge drag adapter: move a note's start while its end stays put,
/// FL's resize-from-left. Goes through remove + re-add rather than writing
/// `start_beat` in place, since moving a note's onset needs the pattern's
/// full lock and the note_off its old position had queued (`removeNote`
/// does both). Capacity can't bite: the slot freed by the remove is the one
/// the re-add takes.
pub fn resizeNoteFromLeft(app: *App, pitch: u7, start_step: u16, new_start_step: u16) bool {
    const pp = currentPatternPlayer(app) orelse return false;
    if (new_start_step == start_step) return false;
    const old_start = stepToBeat(app, start_step);
    const note = pp.noteAt(pitch, old_start) orelse return false;
    const end = note.start_beat + note.duration_beat;
    const new_start = stepToBeat(app, new_start_step);
    if (new_start >= end - 1e-9) return false;
    const velocity = note.velocity;
    const art = note.art;
    const pitch_bend = note.pitch_bend;
    history.recordMelodic(app, app.piano_track);
    pp.removeNote(pitch, old_start);
    _ = pp.tryAddNote(.{
        .pitch = pitch,
        .start_beat = new_start,
        .duration_beat = end - new_start,
        .velocity = velocity,
        .art = art,
        .pitch_bend = pitch_bend,
    });
    app.piano_cursor_pitch = pitch;
    app.piano_cursor_step = new_start_step;
    app.setStatus("note start: {d:.2}b, len {d:.2}b", .{ new_start, end - new_start });
    syncLinkedClip(app);
    return true;
}

/// GUI draw adapter: place a note at `pitch`/`step` and preview it, without
/// opening the keyboard stamp session `toggleOrStamp` would. The GUI has no
/// key-release to close a stamp with, so routing a mouse draw through Enter
/// left one open and silently turned the next h/j/k/l into a drag of the
/// note just drawn; the mouse drag that follows the click shapes its length
/// instead (see `setDrawnLength`).
pub fn insertNoteAt(app: *App, pitch: u7, step: u16, duration_steps: u16) bool {
    const pp = currentPatternPlayer(app) orelse return false;
    if (app.piano_stamp) dropStamp(app);
    if (app.piano_grab) dropGrab(app);
    app.piano_cursor_pitch = pitch;
    app.piano_cursor_step = step;
    const before = pp.note_count;
    insertNoteWithLength(app, @as(f64, @floatFromInt(@max(1, duration_steps))) / stepsPerBeatF(app));
    if (pp.note_count == before) return false;
    app.playNote(app.piano_track, pitch, app.now_ns);
    return true;
}

/// GUI draw-drag adapter: length of the note the same gesture just inserted.
/// No undo entry of its own: the insert's entry already covers the
/// gesture, so one undo takes the drawn note away rather than two.
pub fn setDrawnLength(app: *App, pitch: u7, start_step: u16, duration_steps: u16) void {
    const pp = currentPatternPlayer(app) orelse return;
    const note = pp.noteAt(pitch, stepToBeat(app, start_step)) orelse return;
    const step_beats = 1.0 / stepsPerBeatF(app);
    note.duration_beat = std.math.clamp(@as(f64, @floatFromInt(@max(duration_steps, 1))) * step_beats, step_beats, pp.length_beats);
    app.setStatus("drew {d:.2} beats", .{note.duration_beat});
    syncLinkedClip(app);
}

/// GUI erase-brush adapter: remove one note with no undo entry of its own,
/// so a right-drag across a phrase undoes as one step. The caller records
/// once when the sweep starts, the same split `setVelocity` uses.
pub fn eraseNoteAt(app: *App, pitch: u7, start_beat: f64) bool {
    const pp = currentPatternPlayer(app) orelse return false;
    if (!pp.noteStartsAt(pitch, start_beat)) return false;
    pp.removeNote(pitch, start_beat);
    app.piano_cursor_pitch = pitch;
    app.piano_cursor_step = pattern_mod.clampStep(@round(start_beat * stepsPerBeatF(app)));
    syncLinkedClip(app);
    return true;
}

/// GUI shift+drag adapter: FL's clone-on-drag. `moveNoteTo` has already
/// carried the note to its target, so this puts a copy back where the drag
/// started, reading length and velocity off the moved note. Shares the
/// move's undo entry (captured before either half existed in its new shape),
/// so one undo removes the clone too.
pub fn cloneNoteBack(app: *App, source_pitch: u7, source_step: u16, target_pitch: u7, target_step: u16) bool {
    const pp = currentPatternPlayer(app) orelse return false;
    const moved = pp.noteAt(target_pitch, stepToBeat(app, target_step)) orelse return false;
    const start_beat = stepToBeat(app, source_step);
    if (pp.noteStartsAt(source_pitch, start_beat)) return false;
    if (!pp.tryAddNote(.{
        .pitch = source_pitch,
        .start_beat = start_beat,
        .duration_beat = moved.duration_beat,
        .velocity = moved.velocity,
        .art = moved.art,
        .pitch_bend = moved.pitch_bend,
    })) {
        app.setStatus("pattern full ({d} notes max)", .{pattern_mod.max_notes});
        return false;
    }
    syncLinkedClip(app);
    return true;
}

/// GUI velocity-lane drag adapter: set one note's velocity outright, with the
/// cursor, status, and linked-clip writeback `<`/`>` use. Deliberately does
/// NOT push undo - a drag calls this every frame, so the caller records one
/// entry for the whole gesture (see the GUI's `recordVelocityGesture`, the
/// same split the automation lane's drag drawing uses).
pub fn setVelocity(app: *App, pitch: u7, start_step: u16, velocity: f32) bool {
    return setNoteField(app, .velocity, pitch, start_step, velocity);
}

/// `setVelocity` for any per-note field - what the GUI lane writes once it
/// can draw more than velocity. Same no-undo contract.
pub fn setNoteField(app: *App, field: ws.dsp.pattern.NoteField, pitch: u7, start_step: u16, value: f32) bool {
    const pp = currentPatternPlayer(app) orelse return false;
    app.piano_cursor_pitch = pitch;
    app.piano_cursor_step = start_step;
    const note = pp.noteAt(pitch, stepToBeat(app, start_step)) orelse return false;
    const r = field.range();
    const wanted = std.math.clamp(value, r[0], r[1]);
    if (@abs(wanted - field.get(note.*)) < 1e-4) return false;
    field.set(note, wanted);
    var buf: [16]u8 = undefined;
    app.setStatus("{s}: {s}", .{ field.label(), field.format(wanted, &buf) });
    syncLinkedClip(app);
    return true;
}

/// GUI pitch-expression lane adapters. Undo stays with caller because a
/// dragged breakpoint reports one update per frame, matching `setNoteField`.
pub fn setPitchBendPoint(app: *App, pitch: u7, start_step: u16, beat: f64, semitones: f32) bool {
    const pp = currentPatternPlayer(app) orelse return false;
    const note = pp.noteAt(pitch, stepToBeat(app, start_step)) orelse return false;
    if (note.duration_beat <= 0.0) return false;
    const position: f32 = @floatCast(std.math.clamp(beat / note.duration_beat, 0.0, 1.0));
    if (!note.pitch_bend.setPoint(position, semitones)) {
        app.setStatus("pitch bend full ({d} points max)", .{ws.dsp.pattern.max_pitch_bend_points});
        return false;
    }
    app.piano_cursor_pitch = pitch;
    app.piano_cursor_step = start_step;
    syncLinkedClip(app);
    return true;
}

pub fn movePitchBendPoint(app: *App, pitch: u7, start_step: u16, index: usize, beat: f64, semitones: f32) bool {
    const pp = currentPatternPlayer(app) orelse return false;
    const note = pp.noteAt(pitch, stepToBeat(app, start_step)) orelse return false;
    if (note.duration_beat <= 0.0) return false;
    const position: f32 = @floatCast(std.math.clamp(beat / note.duration_beat, 0.0, 1.0));
    if (!note.pitch_bend.movePoint(index, position, semitones)) return false;
    syncLinkedClip(app);
    return true;
}

pub fn removePitchBendPoint(app: *App, pitch: u7, start_step: u16, beat: f64) bool {
    const pp = currentPatternPlayer(app) orelse return false;
    const note = pp.noteAt(pitch, stepToBeat(app, start_step)) orelse return false;
    if (note.duration_beat <= 0.0) return false;
    const position: f32 = @floatCast(std.math.clamp(beat / note.duration_beat, 0.0, 1.0));
    if (!note.pitch_bend.removePoint(position)) return false;
    syncLinkedClip(app);
    return true;
}

/// `<`/`>`: step the selected field by `dir` of its own step size, scaled by
/// any count prefix. The per-field step lives on `NoteField` so a count of 3
/// means the same "three notches" whichever field is selected.
fn nudgeSelected(app: *App, dir: i32) void {
    const field = app.piano_note_field;
    const scale: f32 = @floatFromInt(app.takeCount());
    nudgeNoteField(app, field, @as(f32, @floatFromInt(dir)) * field.step() * scale);
}

/// `f`/`F`: pick which per-note value `<`/`>` edits. Reports the cursor
/// note's current value for the newly selected field, so the readout that
/// answers "what am I about to change" is the same one the nudge prints.
fn cycleNoteField(app: *App, delta: i32) void {
    app.piano_note_field = app.piano_note_field.cycle(delta);
    const field = app.piano_note_field;
    const pp = currentPatternPlayer(app) orelse {
        app.setStatus("</> now edits {s}", .{field.label()});
        return;
    };
    if (noteAtCursor(app, pp)) |n| {
        var buf: [16]u8 = undefined;
        app.setStatus("</> now edits {s} - this note: {s}", .{ field.label(), field.format(field.get(n.*), &buf) });
    } else {
        app.setStatus("</> now edits {s}", .{field.label()});
    }
}

/// Nudge one per-note field on the note under the cursor, clamped to that
/// field's own range (see `NoteField.set`).
fn nudgeNoteField(app: *App, field: ws.dsp.pattern.NoteField, delta: f32) void {
    const pp = currentPatternPlayer(app) orelse return;
    if (noteAtCursor(app, pp)) |n| {
        history.push(app, history.captureMelodic(app, app.piano_track));
        field.set(n, field.get(n.*) + delta);
        app.last_edit = .{ .piano_nudge_note_field = .{ .field = field, .delta = delta } };
        var buf: [16]u8 = undefined;
        app.setStatus("{s}: {s}", .{ field.label(), field.format(field.get(n.*), &buf) });
        syncLinkedClip(app);
    } else {
        app.setStatus("no note under cursor", .{});
    }
}
// zig fmt: on

/// Clip-editing writeback: copy the pattern player's notes into the
/// linked arrangement clip (the clip owns the data; the player is its
/// working copy). Cheap no-op when nothing is linked; drops the link if
/// the clip vanished from under us (deleted, evicted, lane cleared).
pub fn syncLinkedClip(app: *App) void {
    const link = app.piano_clip_link orelse return;
    if (link.track != app.piano_track) return;
    if (link.track >= app.session.racks.items.len or
        app.session.racks.items[link.track].pattern_player == null)
    {
        app.piano_clip_link = null;
        return;
    }
    const pp = &app.session.racks.items[link.track].pattern_player.?;
    const lane = app.session.arrangement.lane(link.track) orelse {
        app.piano_clip_link = null;
        return;
    };
    const clip = lane.clipAt(link.start_tick) orelse {
        app.piano_clip_link = null;
        app.setStatus("clip gone - editing the live pattern now", .{});
        return;
    };
    if (std.meta.activeTag(clip.content) != .melodic) {
        app.piano_clip_link = null;
        return;
    }
    const mel = &clip.content.melodic;

    var buf: [pattern_mod.max_notes]pattern_mod.Note = undefined;
    const count = pp.copyNotes(&buf);
    const owned = app.allocator.dupe(pattern_mod.Note, buf[0..count]) catch {
        app.setStatus("clip sync failed (out of memory)", .{});
        return;
    };
    app.allocator.free(mel.notes);
    mel.notes = owned;
    mel.length_beats = pp.length_beats;
    // Hear the edit if the song timeline is what's playing.
    if (app.session.song_mode) app.session.rebuildSongData();
}

// zig fmt: off
/// Yank the piano roll's whole pattern (notes + loop length) to the
/// app clipboard.
fn yank(app: *App) void {
    const pp = currentPatternPlayer(app) orelse return;
    var clip: PianoClip = .{ .notes = undefined, .count = 0, .length_beats = pp.length_beats };
    clip.count = pp.copyNotes(&clip.notes);
    app.piano_clip = clip;
    app.piano_last_yank = .pattern;
    app.setStatus("yanked {d} notes ({d:.0} beats)", .{ clip.count, clip.length_beats });
}

/// dd: delete every note on the cursor pitch's row - vim's line-delete,
/// where a "line" is one pitch across the whole pattern. Whole-pattern
/// clears are :clear or a full-range visual d; pitch-by-time selections
/// are visual mode's job.
fn clearPitchRow(app: *App) void {
    const pp = currentPatternPlayer(app) orelse return;
    var nbuf: [8]u8 = undefined;
    const name = midi.noteName(app.piano_cursor_pitch, &nbuf);
    // Capture before the edit, but only push it if something was actually
    // removed - a dd on an empty row shouldn't dirty or record a no-op step.
    var entry = history.captureMelodic(app, app.piano_track);
    const removed = pp.removeNotesAtPitch(app.piano_cursor_pitch);
    if (removed == 0) {
        if (entry) |*e| e.deinit(app.allocator);
        app.setStatus("no notes on {s}", .{name});
        return;
    }
    history.push(app, entry);
    app.setStatus("cleared {d} notes on {s}", .{ removed, name });
    syncLinkedClip(app);
}
// zig fmt: on

/// "Bar" length in steps under the current grid (straight/triplet) - despite
/// the name, this is one BEAT (stepsPerBeatF steps), matching the drum
/// grid's own hardcoded 4-step word-tier group and the status line's own
/// "bar X.Y" reading (which is a beat count, not a real musical bar - see
/// drawPianoRollStatus in views/piano.zig). Previously multiplied by
/// beats_per_bar for a real musical bar, but that made w/b jump 4x further
/// than the status line's own "bar" number implied and than the drum grid's
/// equivalent motion - user correction: w/b should match the drum machine's
/// granularity, one displayed unit at a time.
fn barLenSteps(app: *App) u16 {
    return app.pianoStepsPerBeat();
}

/// w/b: jump the cursor `delta` beats forward/back (vim's word motion, one
/// tier up from h/l's step granularity) - snaps to the nearest beat boundary
/// first, then moves whole beats from there.
fn jumpBar(app: *App, max_step: u16, delta: i32) void {
    step_grid.jumpBar(&app.piano_cursor_step, delta, max_step, barLenSteps(app));
    ensureVisible(app);
}

/// dw/yw's range end: the last step of the nth beat forward (inclusive),
/// not w's own landing step (the *next* beat's first step): vim's dw
/// word-end nuance, see docs/editing-grammar.md.
fn operatorBarForward(app: *App, max_step: u16, n: i32) void {
    step_grid.operatorBarForward(&app.piano_cursor_step, n, max_step, barLenSteps(app));
}

/// db/yb's range start: the first step of the nth beat back - the anchor
/// (the cursor's position when `d`/`y` was pressed) stays the range's other
/// (inclusive) end, so this covers "back to the start of this-or-an-
/// earlier beat, through where you started."
fn operatorBarBackward(app: *App, max_step: u16, n: i32) void {
    step_grid.operatorBarBackward(&app.piano_cursor_step, n, max_step, barLenSteps(app));
}

/// Arm `d`/`y` as a pending operator - see docs/editing-grammar.md.
fn armOperator(app: *App, op: u8) void {
    app.piano_visual_anchor = app.piano_cursor_step;
    // Linewise: `d3l` clears every pitch across the range it covers. `v`
    // first is the route to a blockwise operator, exactly as in vim.
    app.piano_visual_pitch_anchor = null;
    app.piano_op_pending = op;
    if (op == 'd')
        app.setStatus("d: h/l/H/L/g/G/w/b act on the range, dd clears the cursor pitch's row", .{})
    else
        app.setStatus("y: h/l/H/L/g/G/w/b act on the range, yy yanks the whole pattern", .{});
}

/// Run the armed operator over anchor-to-cursor.
fn finishOperator(app: *App, pp: *pattern_mod.PatternPlayer, op: u8) void {
    if (op == 'd') deleteSelection(app, pp) else yankSelection(app, pp);
}

// zig fmt: off
/// Visual mode's reduced key set - see docs/editing-grammar.md for the
/// swallow-everything-else and digits-fall-through rules every editor shares.
fn handleVisual(app: *App, key: modal_mod.Key, pp: *pattern_mod.PatternPlayer, max_step: u16) bool {
    if (app.piano_visual_edit) return handleVisualEdit(app, key, pp, max_step);
    switch (key) {
        .escape => { exitVisual(app); app.setStatus("selection cancelled", .{}); return true; },
        .enter => { app.piano_visual_edit = true; app.setStatus("editing selection: hjkl moves the notes (HJKL by beat/octave), [] resize, <> velocity, r reverse, i invert, enter/esc stops", .{}); return true; },
        .char => |c| switch (c) {
            'h' => { moveStep(app, max_step, -app.takeCount()); return true; },
            'l' => { moveStep(app, max_step, app.takeCount()); return true; },
            'H' => { moveStep(app, max_step, -stepsPerBeat(app) * app.takeCount()); return true; },
            'L' => { moveStep(app, max_step, stepsPerBeat(app) * app.takeCount()); return true; },
            // j/k/J/K extend the selection down/up the pitch axis, like
            // every other motion in visual mode and like vim itself - a
            // no-op under `V`, where every pitch is already in. They used to
            // transpose the selected notes, which is a transformation rather
            // than a motion; that moved to `+`/`-` (count-scaled, so `12+`
            // is an octave) and still keeps the selection live, so + + +
            // walks a phrase up by ear the way k k k used to.
            'j' => { movePitch(app, -app.takeCount()); return true; },
            'k' => { movePitch(app, app.takeCount()); return true; },
            'J' => { movePitch(app, -12 * app.takeCount()); return true; },
            'K' => { movePitch(app, 12 * app.takeCount()); return true; },
            '-' => { transposeSelection(app, pp, -app.takeCount()); return true; },
            '+' => { transposeSelection(app, pp, app.takeCount()); return true; },
            // `<`/`>` slide the notes a step in time (the indent metaphor),
            // `o` bounces the cursor to the selection's other corner (vim),
            // all count-scaled.
            '<' => { slideSelection(app, pp, max_step, -app.takeCount()); return true; },
            '>' => { slideSelection(app, pp, max_step, app.takeCount()); return true; },
            'r' => { reverseSelection(app, pp); return true; },
            'i' => { invertSelection(app, pp); return true; },
            'o' => {
                if (app.piano_visual_anchor) |a| {
                    app.piano_visual_anchor = app.piano_cursor_step;
                    app.piano_cursor_step = a;
                }
                // Blockwise selections bounce both axes, so `o` lands on the
                // opposite corner of the rectangle.
                if (app.piano_visual_pitch_anchor) |a| {
                    app.piano_visual_pitch_anchor = app.piano_cursor_pitch;
                    app.piano_cursor_pitch = a;
                }
                ensureVisible(app);
                return true;
            },
            'w' => { jumpBar(app, max_step, app.takeCount()); return true; },
            'b' => { jumpBar(app, max_step, -app.takeCount()); return true; },
            'g' => { app.piano_cursor_step = 0; ensureVisible(app); return true; },
            'G' => { if (max_step > 0) app.piano_cursor_step = max_step - 1; ensureVisible(app); return true; },
            '0' => {
                if (app.modal.count > 0) return false;
                app.piano_cursor_step = 0;
                ensureVisible(app);
                return true;
            },
            'y' => { yankSelection(app, pp); return true; },
            'd' => { deleteSelection(app, pp); return true; },
            'p', 'P' => { pasteSelection(app, pp, 1); return true; },
            '1'...'9' => return false,
            else => return true,
        },
        else => return true,
    }
}
// zig fmt: on

/// Visual mode's edit sub-mode (`enter`): the same hjkl fingers, but every
/// motion moves the *notes* instead of the selection. Shifted motions take
/// the musical step up from the unshifted one - a beat instead of a step,
/// an octave instead of a semitone - so a phrase can be walked into place
/// coarse-then-fine without reaching for counts.
fn handleVisualEdit(app: *App, key: modal_mod.Key, pp: *pattern_mod.PatternPlayer, max_step: u16) bool {
    switch (key) {
        .escape, .enter => {
            app.piano_visual_edit = false;
            app.setStatus("visual selection", .{});
        },
        .char => |c| switch (c) {
            'h' => slideSelection(app, pp, max_step, -app.takeCount()),
            'l' => slideSelection(app, pp, max_step, app.takeCount()),
            'H' => slideSelection(app, pp, max_step, -stepsPerBeat(app) * app.takeCount()),
            'L' => slideSelection(app, pp, max_step, stepsPerBeat(app) * app.takeCount()),
            'j' => transposeSelection(app, pp, -app.takeCount()),
            'k' => transposeSelection(app, pp, app.takeCount()),
            'J' => transposeSelection(app, pp, -12 * app.takeCount()),
            'K' => transposeSelection(app, pp, 12 * app.takeCount()),
            '[' => shapeSelection(app, pp, -1.0 / stepsPerBeatF(app) * @as(f64, @floatFromInt(app.takeCount())), 0),
            ']' => shapeSelection(app, pp, 1.0 / stepsPerBeatF(app) * @as(f64, @floatFromInt(app.takeCount())), 0),
            '<' => shapeSelection(app, pp, 0, -app.piano_note_field.step() * @as(f32, @floatFromInt(app.takeCount()))),
            '>' => shapeSelection(app, pp, 0, app.piano_note_field.step() * @as(f32, @floatFromInt(app.takeCount()))),
            ';' => nudgeSelectionMicro(app, pp, -app.takeCount()),
            '\'' => nudgeSelectionMicro(app, pp, app.takeCount()),
            'f' => cycleNoteField(app, 1),
            'F' => cycleNoteField(app, -1),
            'r' => reverseSelection(app, pp),
            'i' => invertSelection(app, pp),
            '0'...'9' => return false,
            else => {},
        },
        else => {},
    }
    return true;
}

/// `v`/`V`: arm a visual selection on the step axis, with the pitch axis
/// either anchored to the cursor pitch (`v`, blockwise) or left open (`V`,
/// linewise - every pitch, visual mode's original behaviour).
fn enterVisual(app: *App, blockwise: bool) void {
    app.piano_visual_anchor = app.piano_cursor_step;
    app.piano_visual_pitch_anchor = if (blockwise) app.piano_cursor_pitch else null;
    app.modal.mode = .visual;
    if (blockwise)
        app.setStatus("visual: h/l extend, j/k grow the pitch block, +/- transpose, </> slide, o corner, y/d/p, esc", .{})
    else
        app.setStatus("visual line: h/l extend (every pitch), +/- transpose, </> slide, o other end, y/d/p, esc", .{});
}

/// Leave visual mode, clearing both anchors so the selection can't linger.
fn exitVisual(app: *App) void {
    _ = app.modal.setMode(.normal);
    app.piano_visual_anchor = null;
    app.piano_visual_pitch_anchor = null;
    app.piano_visual_edit = false;
}

/// The selection as the pattern layer sees it: the step range widened to
/// beats, plus the pitch band `v` anchored (or the full MIDI range under
/// `V`, and under the operator forms, which never set a pitch anchor - so
/// `d3l`/`yw` stay linewise exactly as they were).
fn selection(app: *App) pattern_mod.Sel {
    const r = selectionRange(app);
    const rows = step_grid.rowRange(u7, app.piano_visual_pitch_anchor, app.piano_cursor_pitch, 128);
    return .{
        .lo_beat = stepToBeat(app, r.lo),
        .hi_beat = stepToBeat(app, r.hi) + 1.0 / stepsPerBeatF(app),
        .pitch_lo = @intCast(rows.lo),
        .pitch_hi = @intCast(rows.hi),
    };
}

fn commitSelectionEdit(app: *App, entry: anytype, changed: anytype) bool {
    if (changed == 0) {
        var owned = entry;
        if (owned) |*e| e.deinit(app.allocator);
        app.setStatus("no notes selected", .{});
        return false;
    }
    history.push(app, entry);
    return true;
}

fn shapeSelection(app: *App, pp: *pattern_mod.PatternPlayer, duration_delta: f64, velocity_delta: f32) void {
    const entry = history.captureMelodic(app, app.piano_track);
    const changed = pp.shapeNotesInRange(selection(app), duration_delta, 1.0 / stepsPerBeatF(app), app.piano_note_field, velocity_delta);
    if (!commitSelectionEdit(app, entry, changed)) return;
    app.setStatus("edited {d} selected notes", .{changed});
    syncLinkedClip(app);
}

fn nudgeSelectionMicro(app: *App, pp: *pattern_mod.PatternPlayer, ticks: i32) void {
    var entry = history.captureMelodic(app, app.piano_track);
    const dbeat = @as(f64, @floatFromInt(ticks)) / @as(f64, ws.time_grid.ticks_per_beat);
    const moved = pp.shiftNotesInRange(selection(app), 0, dbeat) orelse {
        if (entry) |*e| e.deinit(app.allocator);
        app.setStatus("can't nudge - selection would leave the pattern", .{});
        return;
    };
    if (!commitSelectionEdit(app, entry, moved)) return;
    app.setStatus("nudged {d} selected notes by {d} tick{s}", .{ moved, ticks, if (@abs(ticks) == 1) "" else "s" });
    syncLinkedClip(app);
}

/// Visual `+`/`-`: transpose the selected notes by `dpitch` semitones,
/// staying in visual mode so the shift can be walked by ear. The pitch
/// cursor and (blockwise) anchor ride along, so the selection keeps
/// covering the notes it just moved and a second `+` compounds. All-or-
/// nothing at the MIDI range edges (see shiftNotesInRange), so a chord
/// can't collapse against them.
fn transposeSelection(app: *App, pp: *pattern_mod.PatternPlayer, dpitch: i32) void {
    var entry = history.captureMelodic(app, app.piano_track);
    const moved = pp.shiftNotesInRange(selection(app), dpitch, 0.0) orelse {
        if (entry) |*e| e.deinit(app.allocator);
        app.setStatus("can't transpose - selection would leave the pitch range", .{});
        return;
    };
    if (!commitSelectionEdit(app, entry, moved)) return;
    const cur = @as(i32, app.piano_cursor_pitch) + dpitch;
    app.piano_cursor_pitch = @intCast(std.math.clamp(cur, 0, 127));
    if (app.piano_visual_pitch_anchor) |*a| {
        a.* = @intCast(std.math.clamp(@as(i32, a.*) + dpitch, 0, 127));
    }
    ensureVisible(app);
    app.setStatus("transposed {d} notes {s}{d} st", .{ moved, if (dpitch >= 0) "+" else "", dpitch });
    syncLinkedClip(app);
}

/// Visual `<`/`>`: slide the selected notes `dsteps` steps in time, the
/// anchor and cursor riding along so the selection keeps covering them.
/// All-or-nothing at the pattern edges (see shiftNotesInRange).
fn slideSelection(app: *App, pp: *pattern_mod.PatternPlayer, max_step: u16, dsteps: i32) void {
    const dbeat = @as(f64, @floatFromInt(dsteps)) / stepsPerBeatF(app);
    var entry = history.captureMelodic(app, app.piano_track);
    const moved = pp.shiftNotesInRange(selection(app), 0, dbeat) orelse {
        if (entry) |*e| e.deinit(app.allocator);
        app.setStatus("can't slide - selection would leave the pattern", .{});
        return;
    };
    if (!commitSelectionEdit(app, entry, moved)) return;
    step_grid.moveClamped(&app.piano_cursor_step, dsteps, max_step);
    if (app.piano_visual_anchor) |*a| step_grid.moveClamped(a, dsteps, max_step);
    ensureVisible(app);
    app.setStatus("slid {d} notes {s}{d} steps", .{ moved, if (dsteps >= 0) "+" else "", dsteps });
    syncLinkedClip(app);
}

/// Visual `r`: retrograde - time-mirror the selected notes so the figure
/// plays backwards (each note ends where it used to begin). The selection
/// stays live, so a second `r` flips it straight back by ear.
fn reverseSelection(app: *App, pp: *pattern_mod.PatternPlayer) void {
    const entry = history.captureMelodic(app, app.piano_track);
    const moved = pp.reverseNotesInRange(selection(app));
    if (!commitSelectionEdit(app, entry, moved)) return;
    app.setStatus("reversed {d} notes", .{moved});
    syncLinkedClip(app);
}

/// Visual `i`: melodic inversion - fold the selected notes around their own
/// pitch midpoint (rising figure becomes falling). The selection stays live,
/// so a second `i` folds it straight back, and it pairs with `r` the way
/// retrograde and inversion pair in counterpoint.
fn invertSelection(app: *App, pp: *pattern_mod.PatternPlayer) void {
    const entry = history.captureMelodic(app, app.piano_track);
    const moved = pp.invertNotesInRange(selection(app));
    if (!commitSelectionEdit(app, entry, moved)) return;
    app.setStatus("inverted {d} notes", .{moved});
    syncLinkedClip(app);
}

fn selectionRange(app: *App) step_grid.StepRange(u16) {
    return step_grid.selectionRange(u16, app.piano_visual_anchor, app.piano_cursor_step);
}

/// Yank every note the selection covers into the range clipboard, rebased
/// so the range's first step is beat 0. Pitches are kept absolute: a
/// blockwise yank of one voice pastes back at the pitch it was written at,
/// not transposed onto wherever the cursor happens to sit.
fn yankSelection(app: *App, pp: *pattern_mod.PatternPlayer) void {
    const r = selectionRange(app);
    const sel = selection(app);
    var clip: PianoClip = .{ .notes = undefined, .count = 0, .length_beats = sel.hi_beat - sel.lo_beat };
    clip.count = pp.copyNotesInRange(sel, &clip.notes);
    app.piano_range_clip = clip;
    app.piano_last_yank = .range;
    app.setStatus("yanked {d} notes ({d} steps)", .{ clip.count, r.hi - r.lo + 1 });
    exitVisual(app);
}

/// Delete every note the selection covers.
fn deleteSelection(app: *App, pp: *pattern_mod.PatternPlayer) void {
    const r = selectionRange(app);
    history.push(app, history.captureMelodic(app, app.piano_track));
    const removed = pp.removeNotesInRange(selection(app));
    app.last_edit = .{ .piano_range_delete = .{ .width = r.hi - r.lo + 1 } };
    app.setStatus("deleted {d} notes", .{removed});
    syncLinkedClip(app);
    exitVisual(app);
}

/// Paste the range clipboard starting at the cursor step, overwriting
/// whatever already sits at each destination pitch/step. A count tiles
/// the yank back-to-back (`3p` = three copies, each one yank-length
/// later) - the loop-building gesture; copies clamp against the pattern
/// end like a single paste always has.
fn pasteSelection(app: *App, pp: *pattern_mod.PatternPlayer, reps: u32) void {
    const clip = app.piano_range_clip orelse {
        app.setStatus("nothing yanked - select a range and y first", .{});
        exitVisual(app);
        return;
    };
    var before = history.captureMelodic(app, app.piano_track);
    const cursor_beat = stepToBeat(app, app.piano_cursor_step);
    const reps_wanted = @max(1, reps);
    var pasted: u32 = 0;
    var rep: u32 = 0;
    while (rep < reps_wanted) : (rep += 1) {
        const base_beat = cursor_beat + @as(f64, @floatFromInt(rep)) * clip.length_beats;
        if (base_beat >= pp.length_beats) break;
        for (clip.notes[0..clip.count]) |n| {
            var note = n;
            note.start_beat = std.math.clamp(base_beat + n.start_beat, 0, @max(0, pp.length_beats - 1.0 / stepsPerBeatF(app)));
            pp.removeNote(note.pitch, note.start_beat);
            if (!pp.tryAddNote(note)) {
                if (pasted > 0) {
                    history.push(app, before);
                } else if (before) |*entry| {
                    entry.deinit(app.allocator);
                }
                app.setStatus("pattern full after {d} pasted notes", .{pasted});
                syncLinkedClip(app);
                exitVisual(app);
                return;
            }
            pasted += 1;
        }
    }
    history.push(app, before);
    app.last_edit = .piano_range_paste;
    if (rep < reps_wanted)
        app.setStatus("pasted {d} notes ({d} of {d} copies) - ran out of pattern", .{ pasted, rep, reps_wanted })
    else
        app.setStatus("pasted {d} notes", .{pasted});
    syncLinkedClip(app);
    exitVisual(app);
}

// zig fmt: off
/// Replace this track's pattern with the yanked one.
fn paste(app: *App) void {
    const pp = currentPatternPlayer(app) orelse return;
    if (app.piano_clip) |*clip| {
        history.push(app, history.captureMelodic(app, app.piano_track));
        pp.setNotes(clip.notes[0..clip.count], clip.length_beats);
        app.setStatus("pasted {d} notes ({d:.0} beats)", .{ clip.count, clip.length_beats });
        syncLinkedClip(app);
    } else app.setStatus("nothing yanked - y copies the pattern", .{});
}

fn deleteNote(app: *App) void {
    const pp = currentPatternPlayer(app) orelse return;
    const note = noteAtCursor(app, pp) orelse return;
    history.push(app, history.captureMelodic(app, app.piano_track));
    pp.removeNote(note.pitch, note.start_beat);
    var nbuf: [5]u8 = undefined;
    app.setStatus("removed {s}", .{midi.noteName(app.piano_cursor_pitch, &nbuf)});
    syncLinkedClip(app);
}
// zig fmt: on

// Column/row layout mirrors views/piano.zig's drawPianoRoll exactly: a
// 6-char prefix (pitch label + "│"), then one cell per step, `App.pianoCellWidth()`
// chars wide (no interleaved separators inside the cell width, unlike the
// drum grid). 3 header rows (title, beat ruler, loop/playhead marker)
// precede the note rows.
const gutter: usize = 6;
const header_rows: usize = 3;

fn stepAt(scroll_step: u16, x: usize, cw: usize) ?u16 {
    if (x < gutter) return null;
    const col: u16 = @intCast((x - gutter) / cw);
    return scroll_step + col;
}

/// Click an empty cell to place a note and drag right to size it (FL's
/// draw gesture - the drawn length becomes the default for the next one);
/// click an existing note to grab it, same as pressing `M`, and drag to
/// move it, with **shift** leaving a clone behind at the source. Releasing
/// a grab that never moved is a plain click and toggles the note off
/// (matching enter's toggle). **Right**-press deletes the note under the
/// pointer and holding it sweeps an erase brush across the roll, the whole
/// sweep one undo entry. A click in the key gutter previews the pitch.
/// Scroll moves the pitch cursor, **ctrl**+scroll an octave at a time,
/// **shift**+scroll the step cursor, and **alt**+scroll micro-nudges the
/// current note. Same modifier set as GUI roll.
pub fn handleMouse(app: *App, ev: modal_mod.MouseEvent, row: usize, cols: u16) void {
    _ = cols; // column count is derived from scroll + cell width, not terminal-width-dependent
    const pp = currentPatternPlayer(app) orelse return;
    const max_step: u16 = pattern_mod.clampStep(pp.length_beats * stepsPerBeatF(app));

    // zig fmt: off
    switch (ev.kind) {
        .scroll_up   => { if (ev.alt) nudgeNoteMicro(app, -app.takeCount()) else if (ev.shift) moveStep(app, max_step, -1) else movePitch(app, if (ev.ctrl) 12 else 1); return; },
        .scroll_down => { if (ev.alt) nudgeNoteMicro(app,  app.takeCount()) else if (ev.shift) moveStep(app, max_step,  1) else movePitch(app, if (ev.ctrl) -12 else -1); return; },
        else => {},
    }
    // zig fmt: on

    if (ev.kind == .release) {
        // The gesture flags outlive the row/column checks below - a release
        // that lands off the grid (or in the gutter) still has to end the
        // stroke it started.
        app.piano_mouse_draw = false;
        app.piano_erase_active = false;
    }

    if (row < header_rows) return;
    const r = row - header_rows;
    const pitch_i: i32 = @as(i32, app.piano_scroll_pitch) - @as(i32, @intCast(r));
    if (pitch_i < 0 or pitch_i > 127) return;
    const pitch: u7 = @intCast(pitch_i);

    // Key gutter: press (or slide down the keys) to hear the pitch, the
    // GUI roll's preview keyboard. Selects the row too, like the drum and
    // slicer gutters. A grab/draw whose pointer wanders over the gutter
    // stays a grab/draw - the note being dragged owns the cursor.
    if (ev.x < gutter) {
        if (app.piano_grab or app.piano_mouse_draw) return;
        if (ev.kind != .press and ev.kind != .drag) return;
        if (ev.kind == .drag and pitch == app.piano_cursor_pitch) return;
        app.piano_cursor_pitch = pitch;
        app.playNote(app.piano_track, pitch, app.now_ns);
        return;
    }

    const step = stepAt(app.piano_scroll_step, ev.x, app.pianoCellWidth()) orelse return;
    if (step >= max_step) return;

    // Right button: the erase brush, on press and for as long as it's held.
    if (ev.button == .right and (ev.kind == .press or ev.kind == .drag)) {
        const covering = pp.noteCovering(pitch, stepToBeat(app, step)) orelse return;
        if (app.piano_stamp) dropStamp(app);
        if (app.piano_grab) dropGrab(app);
        if (!app.piano_erase_active) {
            history.recordMelodic(app, app.piano_track);
            app.piano_erase_active = true;
        }
        _ = eraseNoteAt(app, covering.pitch, covering.start_beat);
        return;
    }

    switch (ev.kind) {
        .press => {
            // A click elsewhere ends any active grab/stamp session first -
            // otherwise it stays set (mouse input skips the keyboard-only
            // stamp/grab block in handleKey) and silently reinterprets the
            // next ordinary keystroke as a drag/resize on whatever note the
            // cursor now sits on.
            if (app.piano_stamp) dropStamp(app);
            if (app.piano_grab) dropGrab(app);
            app.piano_clone_source = null;
            app.piano_cursor_step = step;
            app.piano_cursor_pitch = pitch;
            const start_beat = stepToBeat(app, step);
            if (pp.noteCovering(pitch, start_beat)) |note| {
                const note_step = pattern_mod.clampStep(@round(note.start_beat * stepsPerBeatF(app)));
                app.piano_mouse_grab_offset = step - note_step;
                app.piano_cursor_step = note_step;
                app.piano_grab = true;
                app.piano_grab_delta = .{};
                if (ev.shift) app.piano_clone_source = .{ .pitch = pitch, .step = note_step };
            } else if (insertNoteAt(app, pitch, step, 1)) {
                app.piano_mouse_draw = true;
            }
        },
        .drag => {
            if (app.piano_mouse_draw) {
                // The note this same press placed, sized to the pointer -
                // no undo entry of its own (see setDrawnLength).
                const len: u16 = @intCast(@max(1, @as(i64, step) - @as(i64, app.piano_cursor_step) + 1));
                setDrawnLength(app, app.piano_cursor_pitch, app.piano_cursor_step, len);
                return;
            }
            if (!app.piano_grab) return;
            const target_step = step -| app.piano_mouse_grab_offset;
            const dstep: i32 = @as(i32, target_step) - @as(i32, app.piano_cursor_step);
            const dpitch: i32 = @as(i32, pitch) - @as(i32, app.piano_cursor_pitch);
            if (dstep == 0 and dpitch == 0) return;
            if (!app.piano_grab_delta.moved) {
                // First real motion of this grab - one undo entry covers
                // the whole drag, same as the keyboard `M` path.
                history.push(app, history.captureMelodic(app, app.piano_track));
                app.piano_grab_delta.moved = true;
            }
            dragNote(app, pp, max_step, dstep, dpitch);
        },
        .release => {
            defer app.piano_clone_source = null;
            if (!app.piano_grab) return;
            if (app.piano_grab_delta.moved) {
                dropGrab(app);
            } else {
                app.piano_grab = false;
                const start_beat = stepToBeat(app, app.piano_cursor_step);
                if (pp.noteStartsAt(app.piano_cursor_pitch, start_beat)) deleteNote(app);
            }
            app.piano_clone_source = null;
        },
        else => {},
    }
}

/// How a piano-roll row should read against the active scale (or, with no
/// scale, the plain black/white keyboard look). `.root` and `.in_scale` are
/// both scale members - a black-key scale tone (e.g. Ab in F minor) must
/// classify the same as a white-key one, or the highlight can't show scales
/// that lean on black keys (most non-C-major ones).
pub const ScaleTone = enum { root, in_scale, out_scale, unscaled_black, unscaled_white };

pub fn scaleTone(scale: ?theory.Scale, pitch: u7) ScaleTone {
    if (scale) |active| {
        if (pitch % 12 == active.root) return .root;
        return if (active.contains(pitch)) .in_scale else .out_scale;
    }
    return if (theory.isBlackKey(pitch)) .unscaled_black else .unscaled_white;
}

test "scaleTone keeps black-key scale members off the out-of-scale dim path" {
    const f_minor: theory.Scale = .{ .root = 5, .kind = .minor };
    try std.testing.expectEqual(ScaleTone.root, scaleTone(f_minor, 65));
    try std.testing.expectEqual(ScaleTone.in_scale, scaleTone(f_minor, 68));
    try std.testing.expectEqual(ScaleTone.out_scale, scaleTone(f_minor, 66));
    try std.testing.expectEqual(ScaleTone.unscaled_black, scaleTone(null, 68));
    try std.testing.expectEqual(ScaleTone.unscaled_white, scaleTone(null, 60));
}
