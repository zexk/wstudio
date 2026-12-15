//! Piano-roll view + its status bar.

const std = @import("std");
const ws = @import("wstudio");
const engine_mod = ws.engine;
const style = @import("../style.zig");
const icons = @import("../../ui/icons.zig");
const piano_ed = @import("../../ui/editors/piano.zig");
const step_grid = @import("../../ui/editors/step_grid.zig");
const theory = ws.theory;

// Bare-name aliases for the shared palette/primitives.
const rst = style.rst;
const bold = style.bold;
const dim = style.dim;
const acc = style.acc;
const grn = style.grn;
const yel = style.yel;
const red = style.red;
const sel = style.sel;
const blu = style.blu;
const mag = style.mag;
const bcyn = style.bcyn;
const bmag = style.bmag;
const endLine = style.endLine;
const hr = style.hr;

// Writes the trailing padding after a step's glyph. When `tick` is set the
// last padding column carries a decorative beat separator instead of a
// blank: the separator rides in the trailing pad of the step BEFORE a
// downbeat, marking the boundary between beats, and shares its column with
// the beat number the header row prints on that same boundary.
fn writeStepPad(w: *std.Io.Writer, pad: usize, tick: bool, tick_color: []const u8) !void {
    if (pad == 0) return;
    if (!tick) {
        try w.splatByteAll(' ', pad);
        return;
    }
    if (pad > 1) try w.splatByteAll(' ', pad - 1);
    try w.writeAll(tick_color);
    try w.writeAll("│");
    try w.writeAll(rst);
}

/// Whether some OTHER melodic track has a note starting or covering this
/// pitch/beat, for `:ghost`'s background overlay. Cheap enough to call per
/// cell: track counts and view sizes are both small in a TUI.
const GhostHit = enum { none, starts, covers };
fn ghostAt(app: anytype, pitch: u7, beat_pos: f64) GhostHit {
    for (0..app.session.racks.items.len) |i| {
        if (i == app.piano_track) continue;
        const pp = if (app.session.racks.items[i].pattern_player) |*p| p else continue;
        if (pp.noteStartsAt(pitch, beat_pos)) return .starts;
        if (pp.noteCovers(pitch, beat_pos)) return .covers;
    }
    return .none;
}

// zig fmt: off
pub fn drawPianoRoll(app: anytype, w: *std.Io.Writer, rows: usize, cols: usize, snap: engine_mod.UiSnapshot) !void {
    if (app.piano_track >= app.session.racks.items.len) return;
    const rack = app.session.racks.items[app.piano_track];
    const pp = if (rack.pattern_player != null)
        &app.session.racks.items[app.piano_track].pattern_player.?
    else {
        // Say so rather than drawing an empty frame - the GUI already does
        // (gui/views/piano.zig), and a blank view reads as a broken one.
        try w.writeAll(bold ++ " PIANO ROLL" ++ rst ++ dim ++ "  choose a melodic instrument" ++ rst);
        try endLine(w);
        for (1..@max(1, rows -| 4)) |_| try endLine(w);
        return;
    };
    // zig fmt: on

    // Steps per beat under the current grid (4 = straight 16ths, 6 = 16th
    // triplets, toggled by `T` - see App.pianoStepsPerBeat).
    const spb: u16 = app.pianoStepsPerBeat();
    const spbf: f64 = @floatFromInt(spb);

    // Playhead step within the loop (maxInt when stopped - never matches a visible step).
    const play_step: u16 = if (snap.playing) blk: {
        // Through the tempo map - see recordNote, which places the notes
        // this playhead has to line up with.
        const raw_beats: f64 = app.session.project.beatAtFrames(snap.position_frames);
        break :blk ws.dsp.pattern.clampStep(@mod(raw_beats, pp.length_beats) * spbf);
    } else std.math.maxInt(u16);

    // zig fmt: off
    const name = if (app.piano_track < app.session.project.tracks.items.len)
        app.session.project.tracks.items[app.piano_track].name
    else "?";
    // zig fmt: on

    try w.writeAll(bold ++ " ");
    try w.writeAll(icons.iconOr(icons.synth ++ " ", ""));
    try w.writeAll("PIANO ROLL" ++ rst);
    try w.print(" \"{s}\"", .{name});
    // Clip-editing mode: show which arrangement clip the edits land in.
    if (app.piano_clip_link) |link| {
        try w.writeAll("  " ++ acc);
        try w.print("clip@bar {d}", .{app.session.project.barAtTick(link.start_tick).bar + 1});
        try w.writeAll(rst);
    } else if (app.session.song_mode) {
        // Unlinked + song mode: this is the scratch pattern buffer, not any
        // clip already placed in the arrangement - it stays silent in the
        // song until stamped (arrangement: enter). Flag it so editing here
        // doesn't get mistaken for editing what's actually playing.
        try w.writeAll("  " ++ red);
        try w.writeAll("SCRATCH  stamp from arrangement with enter");
        try w.writeAll(rst);
    }
    if (app.session.project.scale) |s| {
        try w.writeAll("  " ++ mag);
        try w.print("scale {s} {s}", .{ theory.pitchClassName(s.root), s.kind.label() });
        try w.writeAll(rst);
    }
    if (app.piano_grid == .triplet) {
        try w.writeAll("  " ++ yel ++ "triplet" ++ rst);
    }
    try w.print("  " ++ bcyn ++ "{s}" ++ rst, .{app.piano_division.label()});
    if (app.piano_ghost) {
        try w.writeAll("  " ++ dim ++ "ghost" ++ rst);
    }
    if (app.piano_audition) {
        try w.writeAll("  " ++ dim ++ "audition" ++ rst);
    }
    try endLine(w);

    // 3 internal header rows (title + col labels + loop marker) + vis_rows note
    // rows + the caller's header/transport/status (4 rows total) must fit
    // within `rows`, so max note rows = rows - 7.
    const vis_rows: usize = @min(rows -| 7, 24);
    const left: u16 = app.piano_scroll_step;

    // Show the full loop (+ end-marker column) up to what fits on screen.
    // Prefix = 6 chars (" C4  │"), each step cell is `cw` chars (App.pianoCellWidth,
    // selected with `z`/`Z`: 1 compact, 3 normal, 5 expanded).
    const cw: usize = app.pianoCellWidth();
    const loop_step: u16 = ws.dsp.pattern.clampStep(pp.length_beats * spbf);
    const max_step_cols: usize = (cols -| 6) / cw;
    // `left` can be non-zero after horizontal autoscroll. Do not keep
    // drawing a full-loop-sized window from that offset: it would produce
    // phantom steps (and beat labels) past the loop end.
    const remaining_steps: usize = @as(usize, loop_step -| left);
    const vis_cols: usize = @min(remaining_steps, max_step_cols);

    // Column header: beat numbers sit on the boundary column BEFORE their
    // beat (the same column the note grid's │ separator ticks occupy); every
    // other column stays blank, so the row reads "1           2 ...".
    // The first visible beat's number lands on the last prefix column, atop
    // the note rows' │ prefix separator. Compact (cw==1) has no room for
    // multi-digit numbers without corrupting column alignment, so it falls
    // back to a plain beat tick.
    try w.writeAll(dim);
    if (cw > 1 and left % spb == 0) {
        try w.print("    {d:>2}", .{left / spb + 1});
    } else {
        try w.writeAll("      ");
    }
    try w.writeAll(rst);
    for (0..vis_cols) |col| {
        const step = left + @as(u16, @intCast(col));
        if (cw == 1) {
            if (step % spb == 0) try w.writeAll(dim ++ "|" ++ rst) else try w.writeAll(" ");
        } else if ((col + 1 < vis_cols or step + 1 == loop_step) and (step + 1) % spb == 0) {
            try w.writeAll(dim);
            // The number ends on the group's last column - the same column
            // writeStepPad puts the separator tick in, whatever `cw` is.
            try w.splatByteAll(' ', cw - 2);
            try w.print("{d:>2}", .{(step + 1) / spb + 1});
            try w.writeAll(rst);
        } else {
            try w.splatByteAll(' ', cw);
        }
    }
    try endLine(w);

    // Loop-end / playhead marker row (between header and notes). The plain
    // beat tick rides in the same trailing-padding column the note-grid
    // separator uses (writeStepPad above) so the two lines stay vertically
    // aligned; play/loop markers stay at the step's own leading column since
    // they mark an exact position, not a beat boundary. The prefix itself
    // carries the note rows' permanent │ separator so beat 1's boundary
    // line starts here instead of one row down.
    try w.writeAll(dim ++ "     │" ++ rst);
    for (0..vis_cols) |col| {
        const step = left + @as(u16, @intCast(col));
        if (step == play_step) {
            try w.writeAll(grn ++ bold ++ "▾" ++ rst);
            if (cw > 1) try w.splatByteAll(' ', cw - 1);
        } else if (step + 1 == loop_step) {
            // Unlike the playhead (an exact frame position, leading column),
            // the loop end is a beat-style boundary, so it rides the
            // trailing pad like the beat ticks/numbers so all three line up.
            if (cw > 1) try w.splatByteAll(' ', cw - 1);
            try w.writeAll(acc ++ "┤" ++ rst);
        } else if (cw == 1) {
            if (step % spb == 0) try w.writeAll(dim ++ "│" ++ rst) else try w.writeAll(" ");
        } else {
            const next_downbeat = col + 1 < vis_cols and (step + 1) % spb == 0;
            try w.writeAll(" ");
            try writeStepPad(w, cw - 1, next_downbeat, dim);
        }
    }
    try endLine(w);

    // Visual-mode selection: a step range, spanning either the anchored
    // pitch band (`v`, blockwise) or every pitch row (`V`, linewise - a null
    // pitch anchor). See editors/step_grid.zig's rowRange.
    const visual_active = app.modal.mode == .visual;
    // The edit sub-mode (visual + enter) recolours the whole selection: the
    // same keys now move notes instead of the selection, so the mode has to
    // be readable off the grid, not just the status line.
    const sel_color = if (app.piano_visual_edit) bmag else yel;
    const sel_anchor = app.piano_visual_anchor orelse app.piano_cursor_step;
    const sel_lo: u16 = @min(sel_anchor, app.piano_cursor_step);
    const sel_hi: u16 = @max(sel_anchor, app.piano_cursor_step);
    const sel_pitch = step_grid.rowRange(u7, app.piano_visual_pitch_anchor, app.piano_cursor_pitch, 128);

    // Note rows (top of view = high pitch)
    const top: u7 = app.piano_scroll_pitch;
    for (0..vis_rows) |row| {
        const pitch_i: i32 = @as(i32, top) - @as(i32, @intCast(row));
        if (pitch_i < 0 or pitch_i > 127) {
            try endLine(w);
            continue;
        }
        const pitch: u7 = @intCast(pitch_i);
        const is_cur_row = (pitch == app.piano_cursor_pitch);
        const tone = piano_ed.scaleTone(app.session.project.scale, pitch);
        const row_dim = tone == .out_scale or tone == .unscaled_black;

        var lbuf: [5]u8 = undefined;
        const label = ws.midi.noteName(@intCast(pitch), &lbuf);
        const is_scale_root = tone == .root;
        if (is_scale_root) try w.writeAll(mag ++ bold) else if (row_dim) try w.writeAll(dim);
        try w.print(" {s: <4}", .{label});
        if (is_scale_root or row_dim) try w.writeAll(rst);
        try w.writeAll(dim ++ "│" ++ rst);

        for (0..vis_cols) |col| {
            const step = left + @as(u16, @intCast(col));
            const beat_pos = @as(f64, @floatFromInt(step)) / spbf;
            const is_cur = is_cur_row and (step == app.piano_cursor_step);
            const in_sel = visual_active and step >= sel_lo and step <= sel_hi and
                pitch >= sel_pitch.lo and pitch <= sel_pitch.hi;
            // A shorter note may lie entirely between two coarse snap lines.
            var velocity: ?f32 = null;
            var multiple = false;
            const end = beat_pos + 1.0 / spbf;
            for (pp.notes[0..pp.note_count]) |note| {
                if (note.pitch != pitch or note.start_beat < beat_pos - 1e-9 or note.start_beat >= end - 1e-9) continue;
                if (velocity != null) multiple = true;
                velocity = note.velocity;
            }
            const starts = velocity != null;
            const covers = !starts and pp.noteCovers(pitch, beat_pos);
            const downbeat = step % spb == 0;

            // The beat separator is purely decorative: at cw>1 it rides in
            // the trailing padding of the step BEFORE a downbeat, marking
            // the boundary between beats in the same column as the header's
            // beat number; at cw==1 there is no padding to borrow, so the
            // fallback below colours the downbeat dot itself instead
            // (mirrors arrangement.zig's compact ruler).
            const next_downbeat = (col + 1 < vis_cols or step + 1 == loop_step) and (step + 1) % spb == 0;
            const tick_color = if (in_sel) sel_color else dim;

            // zig fmt: off
            if (is_cur) {
                try w.writeAll(sel);
                if (starts) try w.writeAll(if (multiple) "+" else "[")
                else if (covers) try w.writeAll("=")
                else try w.writeAll("·");
                try w.writeAll(rst);
                try writeStepPad(w, cw -| 1, next_downbeat, tick_color);
            } else if (starts) {
                // Shade the note head by velocity: loud = bold, soft = dim.
                // Selected notes swap the accent for the selection colour.
                // Compact (cw==1) has room for only the head glyph, dropping
                // the "=" tail segment normal width shows alongside it.
                const vel = velocity.?;
                const head = if (vel >= 0.8) bold else if (vel < 0.45) dim else "";
                const note_color = if (in_sel) sel_color else acc;
                try w.writeAll(note_color);
                try w.writeAll(head);
                try w.writeAll(if (multiple) "+" ++ rst else "[" ++ rst);
                if (cw > 1) {
                    try w.writeAll(note_color);
                    try w.writeAll("=" ++ rst);
                    try writeStepPad(w, cw -| 2, next_downbeat, tick_color);
                }
            } else if (covers) {
                try w.writeAll(if (in_sel) sel_color else acc);
                try w.writeAll("=" ++ rst);
                try writeStepPad(w, cw -| 1, next_downbeat, tick_color);
            } else if (in_sel) {
                try w.writeAll(sel_color);
                try w.writeAll("·" ++ rst);
                try writeStepPad(w, cw -| 1, next_downbeat, tick_color);
            } else {
                // cw==1 has no padding column to carry the beat tick, so the
                // downbeat dot itself borrows a distinct colour instead
                // (mirrors arrangement.zig's blu downbeat ruler marker).
                const ghost = if (app.piano_ghost) ghostAt(app, pitch, beat_pos) else .none;
                if (ghost != .none) {
                    try w.writeAll(dim);
                    try w.writeAll(if (ghost == .starts) "[" else "=");
                    try w.writeAll(rst);
                } else {
                    const dot_color = if (cw == 1 and downbeat) blu else if (row_dim) dim else "";
                    if (dot_color.len > 0) try w.writeAll(dot_color);
                    try w.writeAll("·");
                    if (dot_color.len > 0) try w.writeAll(rst);
                }
                try writeStepPad(w, cw -| 1, next_downbeat, tick_color);
            }
        }
        try endLine(w);
    }
    // zig fmt: on

    // used includes the 2 outer rows (header + hr) so padding aligns with drum-grid convention
    const used = 5 + vis_rows;
    for (used..@max(used, rows -| 4)) |_| try endLine(w);
}

// zig fmt: off

// zig fmt: on
