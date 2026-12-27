//! Arrangement (song timeline) input: bar/lane cursor, clip stamping and
//! deletion, play-from-cursor, drum-variant cycling, clip editing via the
//! piano roll, the song/pattern mode toggle, visual-mode range select
//! (v/V, then y/d/p - a bar range over the anchored lane band or, linewise,
//! every lane; a multi-lane edit is one undo entry), and operator+
//! motion grammar (x/d/y - a bar is already this editor's atomic unit, so
//! dd/yy are the tier above it: the whole lane; see the operator-pending
//! block below). The render half lives in views/arrangement.zig.

const std = @import("std");
const ws = @import("wstudio");
const modal_mod = ws.input;
const DrumMachine = ws.dsp.DrumMachine;
const App = @import("../app.zig").App;
const history = @import("../history.zig");
const piano = @import("piano.zig");
const automation = @import("automation.zig");
const step_grid = @import("step_grid.zig");

const max_timeline_tick = std.math.maxInt(u32);

/// The tick-to-source-frame mapping `arrangement.Clip.dropFront` needs, so a
/// front trim consumes exactly the material it cut even when the region does
/// not span its clip. Same conversion `Engine.renderAudioLane` reads a region
/// with: timeline frames through the project's tempo map, then the source's
/// own sample rate over the engine's, then the region's stretch.
const AudioCursor = struct {
    project: *const ws.Project,

    pub fn sourceFrames(self: AudioCursor, source_id: u32, from_tick: u32, ticks: u32, stretch_ratio: f32) u64 {
        const source = self.project.audioSource(source_id) orelse return 0;
        const from_beat = ws.time_grid.tickToBeat(from_tick);
        const to_beat = ws.time_grid.tickToBeat(from_tick +| ticks);
        const timeline = self.project.framesAtBeat(to_beat) -| self.project.framesAtBeat(from_beat);
        const ratio = @as(f64, @floatFromInt(source.sample_rate)) /
            @as(f64, @floatFromInt(@max(self.project.sample_rate, 1))) /
            @as(f64, @max(stretch_ratio, 0.125));
        return @intFromFloat(@as(f64, @floatFromInt(timeline)) * ratio);
    }
};

/// This project's cursor, for every clip edit that trims a clip's front.
fn audioCursor(app: *const App) AudioCursor {
    return .{ .project = &app.session.project };
}

/// Left gutter: " NN name " then the lane's leading separator - shared with
/// the TUI view's draw path so mouse column math and rendering agree. The
/// name field is 8 wide ("e-piano"-sized names showed as "e-pian" at the
/// old 6).
pub const gutter: usize = 13;

/// Arrangement (song timeline) input. The grid cell is the atomic unit:
/// h/l move by one, w/b by a bar, W/B by a clip edge, G to the song's end
/// (or a counted bar), enter stamps the live pattern as a clip, </> shift
/// and +/- edge-resize the clip under the cursor (content loops to fill),
/// ( ) = manage the A/B loop, [/] cycle a drum lane's variant, T toggles
/// song/pattern mode, a opens the automation editor. Operators and
/// visual mode follow the shared grammar (docs/editing-grammar.md),
/// current-lane only. Returns false for unhandled keys so the transport
/// and command line still work; scroll is clamped at draw.
pub fn handleKey(app: *App, key: modal_mod.Key) bool {
    const lane_count = app.session.project.tracks.items.len;

    // Visual mode: a bar-range selection over a lane band (`v`, anchored to
    // the cursor lane and grown with j/k) or every lane (`V`). Motions and
    // range y/d/p live in handleVisual; everything else is swallowed so a
    // stray keypress can't jump views mid-selection.
    if (app.modal.mode == .visual) return handleVisual(app, key, lane_count);

    // Operator-pending: d/y + bar motion on the current lane only, shared
    // grammar (docs/editing-grammar.md). A bar is this editor's atomic
    // unit, so the line tier (dd/yy) is the entire lane.
    if (app.arr_op_pending) |op| {
        app.arr_op_pending = null;
        switch (key) {
            // zig fmt: off
            .escape => { app.arr_visual_anchor = null; app.setStatus("cancelled", .{}); return true; },
            .char => |c| switch (c) {
                '0' => {
                    if (app.modal.count > 0) { app.arr_op_pending = op; return false; }
                    app.arr_cursor_bar = 0;
                    finishOperator(app, op);
                    return true;
                },
                '1'...'9' => { app.arr_op_pending = op; return false; },
                'd', 'y' => {
                    if (c == op) {
                        if (op == 'd') clearLane(app) else yankWholeLane(app);
                    } else app.setStatus("cancelled", .{});
                    return true;
                },
                'h' => { moveBar(app, -app.takeCount()); finishOperator(app, op); return true; },
                'l' => { moveBar(app, app.takeCount()); finishOperator(app, op); return true; },
                'H' => { moveBar(app, -4 * app.takeCount()); finishOperator(app, op); return true; },
                'L' => { moveBar(app, 4 * app.takeCount()); finishOperator(app, op); return true; },
                // dw/yw stop at the end of the nth bar forward rather than
                // on w's own landing cell (the next bar's first), vim's dw
                // nuance - same split the grid editors make.
                'w' => { operatorBarForward(app, app.takeCount()); finishOperator(app, op); return true; },
                'b' => { operatorBarBackward(app, app.takeCount()); finishOperator(app, op); return true; },
                'g' => { app.arr_cursor_bar = 0; finishOperator(app, op); return true; },
                'G' => { gotoEnd(app); finishOperator(app, op); return true; },
                else => { app.arr_visual_anchor = null; app.setStatus("cancelled", .{}); return true; },
            },
            else => { app.arr_visual_anchor = null; app.setStatus("cancelled", .{}); return true; },
        }
    }

    // Multi-key prefixes (docs/editing-grammar.md): `g` and `z` armed below
    // drain on the next key (gs = play from cursor, gg = bar 0, gG = song
    // end, zg = finer grid, zG = coarser). An unknown pair falls through, so
    // a prefix never eats a key it doesn't own.
    if (app.takePrefix(key)) |p| switch (p) {
        'g' => switch (key.char) {
            's' => { playFromCursor(app); return true; },
            'g' => { app.arr_cursor_bar = 0; return true; },
            '0' => {
                if (app.modal.count > 0) return false;
                app.arr_cursor_bar = 0;
                return true;
            },
            'G' => { gotoEnd(app); return true; },
            else => {},
        },
        'z' => switch (key.char) {
            'g' => { zoom(app, 1); return true; },
            'G' => { zoom(app, -1); return true; },
            else => {},
        },
        else => {},
    };

    // Clip-stamp mode: a HELD enter keeps the cursor on the clip it just
    // stamped so h/l edge-resize it live (the same resizeClip `-`/`+` use),
    // mirroring the piano roll's note stamp and the drum grid's step stamp.
    // Releasing enter drops it (`.enter_release`, from frontends that can
    // see key-up) and jumps the cursor past the clip's end for sequential
    // placing; legacy terminals never send the release, so enter/esc still
    // drop explicitly and any other key drops first and is then handled
    // normally below.
    if (app.arr_stamp) {
        switch (key) {
            // zig fmt: off
            .escape, .enter, .enter_release => { dropStamp(app); app.setStatus("clip placed", .{}); return true; },
            .char => |c| switch (c) {
                'h' => { resizeClip(app, -app.takeCount()); return true; },
                'l' => { resizeClip(app, app.takeCount()); return true; },
                // zig fmt: on
                else => dropStamp(app),
            },
            else => dropStamp(app),
        }
    }

    switch (key) {
        .escape, .tab => {
            app.autoSongMode(false);
            app.view = .tracks;
            return true;
        },
        .enter => {
            stampClip(app);
            return true;
        },
        .ctrl_r => {
            history.doRedo(app);
            return true;
        },
        .char => |c| switch (c) {
            // Never insert mode here - piano keys would collide with
            // navigation - so the key is free for the gesture this view
            // actually wants: bring a sample in at the cursor.
            'i' => {
                app.openBrowser(.import_audio);
                return true;
            },
            // Motions take a vim count prefix (3l, 2j, …).
            'h' => {
                moveBar(app, -app.takeCount());
                return true;
            },
            'l' => {
                moveBar(app, app.takeCount());
                return true;
            },
            'H' => {
                moveBar(app, -4 * app.takeCount());
                return true;
            },
            'L' => {
                moveBar(app, 4 * app.takeCount());
                return true;
            },
            // w/b: the bar tier above h/l's grid cell - with a 1/16 grid
            // h/l crawl, so this is how the cursor actually covers a song.
            // W/B are the tier above that again: clip edges on this lane.
            'w' => {
                jumpBar(app, app.takeCount());
                return true;
            },
            'b' => {
                jumpBar(app, -app.takeCount());
                return true;
            },
            'W' => {
                moveClipEdge(app, 1, app.takeCount());
                return true;
            },
            'B' => {
                moveClipEdge(app, -1, app.takeCount());
                return true;
            },
            // g/G are a two-key pair (gg = bar 0, gG = the song's end, or
            // with a count the bar itself - vim's `{n}G` line jump, bars
            // being this editor's lines). `0` is the other end.
            // Vim's own '0': jump-to-start only when no count is pending -
            // otherwise it's a digit continuing the count (10l, 20h, …),
            // same rule modal.zig's generic handleNormal already applies.
            // Falling through with `return false` hands it to modal.handle,
            // whose own '0' case multiplies the pending count.
            'G' => {
                gotoEnd(app);
                return true;
            },
            '0' => {
                if (app.modal.count == 0) {
                    app.arr_cursor_bar = 0;
                    return true;
                }
                return false;
            },
            'j' => {
                moveLane(app, lane_count, app.takeCount());
                return true;
            },
            'k' => {
                moveLane(app, lane_count, -app.takeCount());
                return true;
            },
            // x: vim's char-delete - the clip under the cursor, instantly,
            // no operator needed (a bar is already this editor's atomic
            // unit; see the operator-pending block above).
            'x' => {
                deleteClip(app);
                return true;
            },
            // y is an operator (see armOperator) - yy yanks every clip on
            // the lane, y + a motion yanks the bar range it covers.
            'y' => {
                armOperator(app, 'y');
                return true;
            },
            // d is likewise an operator; dd clears every clip on the lane,
            // d + a motion (h/l/H/L) deletes the range.
            'd' => {
                armOperator(app, 'd');
                return true;
            },
            // p overwrites; P opens room first, then pastes.
            'p' => {
                pasteSelection(app, false, @intCast(app.takeCount()));
                return true;
            },
            'P' => {
                pasteSelection(app, true, @intCast(app.takeCount()));
                return true;
            },
            // v: blockwise - a (lane, bar) rectangle, one lane tall until
            // j/k grow it (which is what visual mode always did here, just
            // without the growing). V: linewise - the bar range across every
            // lane, for cutting or copying a whole section of the song.
            // See step_grid.rowRange; the grid editors split the same way.
            'v' => {
                enterVisual(app, true);
                return true;
            },
            'V' => {
                enterVisual(app, false);
                return true;
            },
            '<' => {
                moveClip(app, -app.takeCount());
                return true;
            },
            '>' => {
                moveClip(app, app.takeCount());
                return true;
            },
            '-' => {
                resizeClip(app, -app.takeCount());
                return true;
            },
            '+' => {
                resizeClip(app, app.takeCount());
                return true;
            },
            '.' => {
                repeatLastEdit(app);
                return true;
            },
            'e' => {
                editClip(app);
                return true;
            },
            // g: play from cursor is the `gs` pair (see the prefix drain
            // above); the bare 'g' arms the prefix.
            'g' => {
                _ = app.armPrefix('g');
                return true;
            },
            'u' => {
                history.doUndo(app);
                return true;
            },
            'U' => {
                history.doRedo(app);
                return true;
            },
            'n' => {
                app.searchArrangement(1);
                return true;
            },
            'N' => {
                app.searchArrangement(-1);
                return true;
            },
            '{' => {
                moveSection(app, -1);
                return true;
            },
            '}' => {
                moveSection(app, 1);
                return true;
            },
            's' => {
                selectSection(app);
                return true;
            },
            // S: scissors. x and d cut material out; this only divides what
            // is there, so the two halves keep playing what one clip did.
            'S' => {
                splitClip(app);
                return true;
            },
            '[' => {
                cycleDrumVariant(app, -1);
                return true;
            },
            ']' => {
                cycleDrumVariant(app, 1);
                return true;
            },
            'a' => {
                automation.switchTo(app, @intCast(app.cursor), cursorTick(app));
                return true;
            },
            '(' => {
                setLoopStart(app);
                return true;
            },
            ')' => {
                setLoopEnd(app);
                return true;
            },
            // `=` toggles the A/B loop (visual `=` sets one from the
            // selection - one loop key, two modes). `b` is the bar motion
            // every other timeline editor already binds it to.
            '=' => {
                toggleLoop(app);
                return true;
            },
            'T' => {
                app.session.setSongMode(!app.session.song_mode);
                app.dirty = true;
                app.setStatus("{s} mode", .{if (app.session.song_mode) "song" else "pattern"});
                return true;
            },
            // z/Z are a two-key pair (zg = finer grid, zG = coarser): 'z'
            // arms the prefix, the follow-up key drains it above.
            'z' => {
                _ = app.armPrefix('z');
                return true;
            },
            // zig fmt: on
            else => return false,
        },
        else => return false,
    }
}

/// Arm `d`/`y` as a pending operator - see docs/editing-grammar.md.
fn armOperator(app: *App, op: u8) void {
    app.arr_visual_anchor = app.arr_cursor_bar;
    // The operator form is single-lane (undo snapshots one lane), so it
    // anchors the lane axis rather than leaving it open the way `V` does.
    app.arr_visual_lane_anchor = app.cursor;
    app.arr_op_pending = op;
    app.setStatus("{c}: h/l/H/L act on the range, {c}{c} acts on the whole lane", .{ op, op, op });
}

/// Run the armed operator over anchor-to-cursor.
fn finishOperator(app: *App, op: u8) void {
    if (op == 'd') deleteSelection(app) else yankSelection(app);
}

/// `dd`/`yy`'s whole-lane range: bar 0 through the last clip's end (the
/// widest range that is guaranteed to catch every clip's start_tick, which is
/// what deleteSelection/yankSelection actually filter on). Saves and
/// restores `arr_cursor_bar` around the call so clearing/yanking the whole
/// lane doesn't otherwise move the cursor, like vim's dd/yy don't jump far.
fn wholeLaneRange(app: *App, lane: *ws.arrangement.Lane, act: *const fn (*App) void) void {
    var hi: u32 = 0;
    for (lane.clips.items) |c| hi = @max(hi, (c.endTick() -| 1) / app.arr_grid.ticks());
    const saved_cursor = app.arr_cursor_bar;
    app.arr_visual_anchor = 0;
    app.arr_cursor_bar = hi;
    act(app);
    app.arr_cursor_bar = saved_cursor;
}

/// `dd`: clear every clip on the current lane - vim's whole-line dd, one
/// tier coarser than x's single-clip delete and h/l's bar range.
fn clearLane(app: *App) void {
    const lane = app.session.arrangement.lane(app.cursor) orelse return;
    // zig fmt: off
    if (lane.clips.items.len == 0) { app.setStatus("lane already empty", .{}); return; }
    wholeLaneRange(app, lane, deleteSelection);
}

/// `yy`: yank every clip on the current lane (the tier above a single
/// clip's `y`+motion range).
fn yankWholeLane(app: *App) void {
    const lane = app.session.arrangement.lane(app.cursor) orelse return;
    if (lane.clips.items.len == 0) { app.setStatus("lane is empty", .{}); return; }
    // zig fmt: on
    wholeLaneRange(app, lane, yankSelection);
}

/// Visual mode's reduced key set - see docs/editing-grammar.md for the
/// swallow-everything-else and digits-fall-through rules every editor shares.
fn handleVisual(app: *App, key: modal_mod.Key, lane_count: usize) bool {
    switch (key) {
        // zig fmt: off
        .escape => { exitVisual(app); app.setStatus("selection cancelled", .{}); return true; },
        .char => |c| switch (c) {
            'h' => { moveBar(app, -app.takeCount()); return true; },
            'l' => { moveBar(app, app.takeCount()); return true; },
            'H' => { moveBar(app, -4 * app.takeCount()); return true; },
            'L' => { moveBar(app, 4 * app.takeCount()); return true; },
            'w' => { jumpBar(app, app.takeCount()); return true; },
            'b' => { jumpBar(app, -app.takeCount()); return true; },
            '0' => {
                if (app.modal.count > 0) return false;
                app.arr_cursor_bar = 0;
                return true;
            },
            'g' => { app.arr_cursor_bar = 0; return true; },
            'G' => { gotoEnd(app); return true; },
            'W' => { moveClipEdge(app, 1, app.takeCount()); return true; },
            'B' => { moveClipEdge(app, -1, app.takeCount()); return true; },
            'j' => { moveLane(app, lane_count, app.takeCount()); return true; },
            'k' => { moveLane(app, lane_count, -app.takeCount()); return true; },
            // vim's `o`: bounce the cursor to the selection's other corner
            // (see the drum grid's identical arm).
            'o' => {
                if (app.arr_visual_anchor) |a| {
                    app.arr_visual_anchor = app.arr_cursor_bar;
                    app.arr_cursor_bar = a;
                }
                if (app.arr_visual_lane_anchor) |a| {
                    app.arr_visual_lane_anchor = app.cursor;
                    app.cursor = a;
                }
                return true;
            },
            'y' => { yankSelection(app); return true; },
            'd' => { deleteSelection(app); return true; },
            'D' => { removeTimeSelection(app); return true; },
            'p' => { pasteSelection(app, false, @intCast(app.takeCount())); return true; },
            'P' => { pasteSelection(app, true, @intCast(app.takeCount())); return true; },
            '=' => { loopSelection(app); return true; },
            // zig fmt: on
            '1'...'9' => return false,
            else => return true,
        },
        else => return true,
    }
}

/// `v`/`V`: arm a visual selection on the bar axis, with the lane axis
/// either anchored to the cursor lane (`v`, blockwise - one lane, which is
/// all this editor could ever select before) or left open (`V`, linewise -
/// every lane).
fn enterVisual(app: *App, blockwise: bool) void {
    app.arr_visual_anchor = app.arr_cursor_bar;
    app.arr_visual_lane_anchor = if (blockwise) app.cursor else null;
    app.modal.mode = .visual;
    if (blockwise)
        app.setStatus("visual: h/l extend, j/k grow the lane block, o corner, y/d/p, esc", .{})
    else
        app.setStatus("visual line: h/l extend (every lane), o other end, y/d/p, esc", .{});
}

/// Leave visual mode, clearing both anchors so the selection can't linger.
fn exitVisual(app: *App) void {
    _ = app.modal.setMode(.normal);
    app.arr_visual_anchor = null;
    app.arr_visual_lane_anchor = null;
}

/// The lane band the selection covers: the anchor-to-cursor block, or every
/// lane when the anchor is null (`V`). Unlike the grid editors, the
/// operator forms here anchor the lane too - `d3l` has always been a
/// single-lane cut, and undo still snapshots lanes one at a time unless the
/// edit really is arrangement-wide.
fn laneRange(app: *App) step_grid.RowRange {
    return step_grid.rowRange(usize, app.arr_visual_lane_anchor, app.cursor, app.session.project.tracks.items.len);
}

const BarRange = struct { lo: u32, hi: u32 };

fn selectionRange(app: *App) BarRange {
    const anchor = @min(app.arr_visual_anchor orelse app.arr_cursor_bar, maxCursorBar(app));
    const cursor = @min(app.arr_cursor_bar, maxCursorBar(app));
    const ticks = app.arr_grid.ticks();
    return .{ .lo = @min(anchor, cursor) * ticks, .hi = @max(anchor, cursor) * ticks };
}

fn maxCursorBar(app: *const App) u32 {
    return (max_timeline_tick - 1) / app.arr_grid.ticks();
}

fn cursorTick(app: *const App) u32 {
    return @min(app.arr_cursor_bar, maxCursorBar(app)) * app.arr_grid.ticks();
}

/// Yank selected clip material, clipped to selection boundaries and rebased.
fn yankSelection(app: *App) void {
    const r = selectionRange(app);
    const hi = r.hi +| app.arr_grid.ticks();
    const lanes = laneRange(app);
    var list: std.ArrayListUnmanaged(ws.Clip) = .empty;
    var offsets: std.ArrayListUnmanaged(u16) = .empty;
    // One bail-out for every allocation failure below, so a half-built yank
    // never reaches the clipboard.
    const fail = struct {
        fn run(a: *App, l: *std.ArrayListUnmanaged(ws.Clip), o: *std.ArrayListUnmanaged(u16)) void {
            for (l.items) |*done| done.deinit(a.allocator);
            l.deinit(a.allocator);
            o.deinit(a.allocator);
            a.setStatus("yank failed (out of memory)", .{});
        }
    }.run;
    for (lanes.lo..lanes.hi + 1) |track| {
        const lane = app.session.arrangement.lane(track) orelse continue;
        for (lane.clips.items) |c| {
            if (c.endTick() <= r.lo or c.start_tick >= hi) continue;
            var copy = c.dupe(app.allocator) catch {
                fail(app, &list, &offsets);
                return;
            };
            const clipped_start = @max(copy.start_tick, r.lo);
            const clipped_end = @min(copy.endTick(), hi);
            copy.dropFront(app.allocator, clipped_start - copy.start_tick, audioCursor(app));
            copy.start_tick -= r.lo;
            copy.length_ticks = clipped_end - clipped_start;
            list.append(app.allocator, copy) catch {
                copy.deinit(app.allocator);
                fail(app, &list, &offsets);
                return;
            };
            offsets.append(app.allocator, @intCast(track - lanes.lo)) catch {
                fail(app, &list, &offsets);
                return;
            };
        }
    }
    const owned = list.toOwnedSlice(app.allocator) catch {
        fail(app, &list, &offsets);
        return;
    };
    const owned_offsets = offsets.toOwnedSlice(app.allocator) catch {
        for (owned) |*c| c.deinit(app.allocator);
        app.allocator.free(owned);
        offsets.deinit(app.allocator);
        app.setStatus("yank failed (out of memory)", .{});
        return;
    };
    if (app.arr_range_clip) |old| old.deinit(app.allocator);
    app.arr_range_clip = .{
        .clips = owned,
        .lane_offsets = owned_offsets,
        .width_ticks = hi - r.lo,
        .lane_span = @intCast(lanes.height()),
        .linewise = app.arr_visual_lane_anchor == null,
    };
    app.setStatus("yanked {d} clip(s) over {d} bar(s) x {d} lane(s)", .{ owned.len, barsSpanned(&app.session.project, r.lo, hi - r.lo), lanes.height() });
    exitVisual(app);
}

/// Cut the selected bar range out of the current lane: a clip fully inside
/// the range is deleted, but a clip the range only overlaps part of is
/// trimmed or split so the untouched rest of it survives (see
/// `Lane.cutRange`) - `x`'s single-bar cousin, this editor's `d`/visual-`d`.
fn deleteSelection(app: *App) void {
    const lanes = laneRange(app);
    // One entry for the whole band, so a linewise cut across every lane is
    // still a single `u` (see history.captureLanes / undo.MultiLaneState).
    if (lanes.height() > 1) {
        history.recordLanes(app, lanes.lo, lanes.hi);
    } else history.recordLane(app, @intCast(lanes.lo));
    const r = selectionRange(app);
    const width = (r.hi - r.lo) / app.arr_grid.ticks() + 1;
    const hi = r.hi +| app.arr_grid.ticks();
    var cut: usize = 0;
    for (lanes.lo..lanes.hi + 1) |track| {
        const lane = app.session.arrangement.lane(track) orelse continue;
        lane.cutRange(app.allocator, r.lo, hi, audioCursor(app)) catch {
            app.setStatus("cut failed (out of memory)", .{});
            return;
        };
        cut += 1;
    }
    app.last_edit = .{ .arr_range_delete = .{
        .remove_time = false,
        .width = width,
        .row_offset = step_grid.rowOffset(app.arr_visual_lane_anchor, app.cursor),
    } };
    app.setStatus("cut {d} bar(s) on {d} lane(s)", .{ barsSpanned(&app.session.project, r.lo, hi - r.lo), cut });
    if (app.session.song_mode) app.session.rebuildSongData();
    exitVisual(app);
}

/// Delete selected time and shift later clips left.
fn removeTimeSelection(app: *App) void {
    const lanes = laneRange(app);
    history.recordLanes(app, lanes.lo, lanes.hi);
    const r = selectionRange(app);
    const hi = r.hi +| app.arr_grid.ticks();
    for (lanes.lo..lanes.hi + 1) |track| {
        const lane = app.session.arrangement.lane(track) orelse continue;
        lane.removeTime(app.allocator, r.lo, hi, audioCursor(app)) catch {
            app.setStatus("remove time failed", .{});
            return;
        };
    }
    if (lanes.height() == app.session.project.tracks.items.len) app.session.project.removeTime(r.lo, hi);
    app.last_edit = .{ .arr_range_delete = .{
        .remove_time = true,
        .width = (r.hi - r.lo) / app.arr_grid.ticks() + 1,
        .row_offset = step_grid.rowOffset(app.arr_visual_lane_anchor, app.cursor),
    } };
    app.arr_cursor_bar = r.lo / app.arr_grid.ticks();
    if (app.session.song_mode) app.session.rebuildSongData();
    app.setStatus("removed {d} bar(s) across {d} lane(s)", .{ barsSpanned(&app.session.project, r.lo, hi - r.lo), lanes.height() });
    exitVisual(app);
}

/// How many bars the span `[tick, tick + len)` covers, counted off the meter
/// map rather than divided out of one bar length. Status lines report bars
/// because that is what the ruler above them shows; ticks and grid cells are
/// internal units and reporting either as a bar is how "clip -> bar 9" came
/// out of a move to bar 3.
fn barsSpanned(p: *const ws.Project, tick: u32, len: u32) u32 {
    if (len == 0) return 0;
    return p.barAtTick(tick +| (len - 1)).bar - p.barAtTick(tick).bar + 1;
}

/// First bar boundary at or after `tick` - the exclusive end a loop range
/// wants. A tick already on a downbeat is its own end.
fn barAfter(p: *const ws.Project, tick: u32) u32 {
    const pos = p.barAtTick(tick);
    return if (pos.start_tick == tick) pos.bar else pos.bar + 1;
}

/// Set arrangement loop from selected time.
fn loopSelection(app: *App) void {
    const r = selectionRange(app);
    const p = &app.session.project;
    // barAtTick, not a division by one bar length - see Project.barAtTick.
    p.loop_start_bar = p.barAtTick(r.lo).bar;
    p.loop_end_bar = barAfter(p, r.hi +| app.arr_grid.ticks());
    app.session.project.loop_enabled = true;
    app.dirty = true;
    app.session.syncLoop();
    app.setStatus("loop set from selection", .{});
    exitVisual(app);
}

/// Paste the range clipboard onto the current lane starting at the cursor
/// bar, evicting whatever it overlaps (same rule as stamping/pasting a
/// single clip). Skips clips whose kind doesn't match the lane's
/// instrument. Also the normal-mode `p`/`P` handler - a single clip is just
/// a 1-bar range, so there's no separate single-clip paste path anymore.
/// Jumps the cursor past the rightmost pasted clip for quick sequential
/// pasting (leaves it alone if nothing was actually pasted).
fn pasteSelection(app: *App, insert: bool, reps: u32) void {
    const clip = app.arr_range_clip orelse {
        app.setStatus("nothing yanked - select a range and y first", .{});
        exitVisual(app);
        return;
    };
    const lane_count = app.session.project.tracks.items.len;
    if (lane_count == 0) {
        exitVisual(app);
        return;
    }
    // Where the clipboard's top lane lands: a linewise yank (every lane)
    // keeps its own absolute lanes, so pasting a whole section back can't
    // slide the song down a track; a narrower one lands on the cursor lane,
    // clamped to keep the block on-screen. Same rule the step grids use.
    const base_lane: usize = if (clip.linewise or clip.lane_span >= lane_count)
        0
    else
        @min(app.cursor, lane_count - clip.lane_span);
    const kind_ok = struct {
        fn check(r: ws.Rack, c: ws.Clip) bool {
            return switch (c.content) {
                .melodic => r.pattern_player != null,
                .drum => r.instrument == .drum_machine or r.instrument == .slicer,
                .audio => true,
            };
        }
    }.check;
    const destOf = struct {
        fn run(a: *App, base: usize, offset: u16) ?usize {
            const dest = base + offset;
            if (dest >= a.session.racks.items.len) return null;
            return dest;
        }
    }.run;
    // Skip pushing history (and touching any lane) entirely if nothing in
    // the clipboard matches the instrument of the lane it would land on -
    // matching the old single-clip paste's behavior of leaving undo history
    // untouched on a kind mismatch, rather than recording a no-op entry.
    var any_kind_ok = false;
    var step_clips: [ws.engine.max_tracks]usize = @splat(0);
    for (clip.clips, clip.lane_offsets) |c, off| {
        const dest = destOf(app, base_lane, off) orelse continue;
        const rack = app.session.racks.items[dest];
        if (!kind_ok(rack.*, c)) continue;
        any_kind_ok = true;
        if (reps > 1 and c.content == .drum) {
            // The step players only allocate this many song clip slots.
            const limit = if (rack.instrument == .slicer) ws.dsp.Slicer.max_song_clips else DrumMachine.max_song_clips;
            step_clips[dest] += 1;
            if (step_clips[dest] > limit / reps) {
                app.setStatus("paste exceeds the {d}-clip playback limit on track {d}", .{ limit, dest + 1 });
                exitVisual(app);
                return;
            }
        }
    }
    if (!any_kind_ok) {
        app.setStatus("clip kind doesn't match this track", .{});
        exitVisual(app);
        return;
    }
    const hi_lane = @min(lane_count - 1, base_lane + clip.lane_span - 1);
    const cursor_tick = cursorTick(app);
    const width = @as(u64, clip.width_ticks) * reps;
    if (insert) {
        // Check the whole band before opening a gap in the first lane.
        for (base_lane..hi_lane + 1) |track| {
            const lane = app.session.arrangement.lane(track) orelse continue;
            if (width > max_timeline_tick - @max(cursor_tick, lane.lengthTicks())) {
                app.setStatus("insert would exceed the timeline", .{});
                exitVisual(app);
                return;
            }
        }
    }
    if (hi_lane > base_lane or (insert and lane_count == 1)) {
        history.recordLanes(app, base_lane, hi_lane);
    } else history.recordLane(app, @intCast(base_lane));
    var pasted: usize = 0;
    if (insert) {
        for (base_lane..hi_lane + 1) |track| {
            const lane = app.session.arrangement.lane(track) orelse continue;
            lane.insertTime(app.allocator, cursor_tick, @intCast(width), audioCursor(app)) catch {
                app.setStatus("insert time failed", .{});
                return;
            };
        }
        if (clip.lane_span >= lane_count) app.session.project.insertTime(cursor_tick, @intCast(width));
    }
    var end_tick = cursor_tick;
    var start = cursor_tick;
    for (0..reps) |_| {
        for (clip.clips, clip.lane_offsets) |c, off| {
            const dest = destOf(app, base_lane, off) orelse continue;
            if (!kind_ok(app.session.racks.items[dest].*, c)) continue;
            if (c.endTick() > max_timeline_tick - start) continue;
            const lane = app.session.arrangement.lane(dest) orelse continue;
            var copy = c.dupe(app.allocator) catch continue;
            copy.start_tick += start;
            lane.place(app.allocator, copy) catch continue;
            end_tick = @max(end_tick, copy.endTick());
            pasted += 1;
        }
        if (clip.width_ticks > max_timeline_tick - start) break;
        start += clip.width_ticks;
    }
    if (pasted > 0) app.arr_cursor_bar = @min(maxCursorBar(app), end_tick / app.arr_grid.ticks());
    app.last_edit = .{ .arr_range_paste = .{ .insert = insert, .reps = reps } };
    if (app.session.song_mode) app.session.rebuildSongData();
    const wanted = clip.clips.len *| reps;
    if (pasted < wanted)
        app.setStatus("pasted {d} of {d} clip(s) - some didn't fit or match", .{ pasted, wanted })
    else
        app.setStatus("pasted {d} clip(s)", .{pasted});
    exitVisual(app);
}

/// `.`: replay the last compound edit (a clip move, a clip resize, or a
/// visual range delete/paste) at the current cursor. No-op ("nothing to
/// repeat") if the last edit came from a different editor or there wasn't
/// one.
fn repeatLastEdit(app: *App) void {
    switch (app.last_edit) {
        .arr_move_clip => |v| moveClip(app, v.delta),
        .arr_resize_clip => |v| resizeClip(app, v.delta),
        .arr_range_delete => |v| {
            app.arr_visual_anchor = app.arr_cursor_bar +| (v.width - 1);
            app.arr_visual_anchor.? = @min(app.arr_visual_anchor.?, maxCursorBar(app));
            app.arr_visual_lane_anchor = step_grid.repeatRow(usize, v.row_offset, app.cursor, app.session.project.tracks.items.len);
            if (v.remove_time) removeTimeSelection(app) else deleteSelection(app);
            app.last_edit = .{ .arr_range_delete = v };
        },
        .arr_range_paste => |v| pasteSelection(app, v.insert, v.reps),
        else => app.setStatus("nothing to repeat", .{}),
    }
}

fn moveBar(app: *App, delta: i64) void {
    const nb = @as(i64, app.arr_cursor_bar) + delta;
    app.arr_cursor_bar = @intCast(std.math.clamp(nb, 0, maxCursorBar(app)));
}

/// Grid cells per musical bar - w/b's jump unit and `{n}G`'s bar math. The
/// cursor counts grid cells (`arr_grid`), which at 1/4 is a beat and at
/// 1/128 far less, so a bar is however many of those fit; a grid coarser
/// than a bar floors at one cell.
fn cellsPerBar(app: *const App) u32 {
    return @max(1, ws.time_grid.barTicks(app.session.project.beats_per_bar, app.session.project.meter_denominator) / app.arr_grid.ticks());
}

/// `w`/`b`: jump whole bars, snapping to the bar line first - the shared
/// step-grid motion, with cells for steps (see step_grid.jumpBar). The
/// timeline is unbounded, so the "step count" is the cursor's own ceiling.
fn jumpBar(app: *App, delta: i32) void {
    step_grid.jumpBar(&app.arr_cursor_bar, delta, @as(i64, maxCursorBar(app)) + 1, cellsPerBar(app));
}

fn operatorBarForward(app: *App, n: i32) void {
    step_grid.operatorBarForward(&app.arr_cursor_bar, n, @as(i64, maxCursorBar(app)) + 1, cellsPerBar(app));
}

fn operatorBarBackward(app: *App, n: i32) void {
    step_grid.operatorBarBackward(&app.arr_cursor_bar, n, @as(i64, maxCursorBar(app)) + 1, cellsPerBar(app));
}

/// `G`: the last cell holding song material (the arrangement's end), or
/// `{n}G`: the start of musical bar n, 1-based like the ruler prints them.
fn gotoEnd(app: *App) void {
    if (app.modal.count > 0) {
        const bar: u32 = @intCast(@max(app.takeCount(), 1) - 1);
        app.arr_cursor_bar = @min(bar *| cellsPerBar(app), maxCursorBar(app));
        return;
    }
    const end = app.session.arrangement.lengthTicks();
    app.arr_cursor_bar = if (end == 0) 0 else (end - 1) / app.arr_grid.ticks();
}

fn moveSection(app: *App, direction: i8) void {
    const sections = app.session.project.sections.items;
    const tick = cursorTick(app);
    if (direction > 0) {
        for (sections) |section| {
            if (section.tick > tick) {
                app.arr_cursor_bar = section.tick / app.arr_grid.ticks();
                return;
            }
        }
    } else {
        var i = sections.len;
        while (i > 0) {
            i -= 1;
            if (sections[i].tick < tick) {
                app.arr_cursor_bar = sections[i].tick / app.arr_grid.ticks();
                return;
            }
        }
    }
    app.setStatus("no more sections", .{});
}

fn moveClipEdge(app: *App, direction: i8, count: i32) void {
    const lane = app.session.arrangement.lane(app.cursor) orelse return;
    var tick = cursorTick(app);
    for (0..@intCast(@max(count, 1))) |_| {
        var found: ?u32 = null;
        for (lane.clips.items) |clip| {
            for ([_]u32{ clip.start_tick, clip.endTick() }) |edge| {
                if (direction > 0 and edge > tick and (found == null or edge < found.?)) found = edge;
                if (direction < 0 and edge < tick and (found == null or edge > found.?)) found = edge;
            }
        }
        tick = found orelse break;
    }
    app.arr_cursor_bar = tick / app.arr_grid.ticks();
}

fn selectSection(app: *App) void {
    const sections = app.session.project.sections.items;
    if (sections.len == 0) {
        app.setStatus("no sections", .{});
        return;
    }
    const tick = cursorTick(app);
    var current: usize = 0;
    for (sections, 0..) |section, i| {
        if (section.tick > tick) break;
        current = i;
    }
    const lo = sections[current].tick;
    const hi = if (current + 1 < sections.len) sections[current + 1].tick else app.session.arrangement.lengthTicks();
    if (hi <= lo) {
        app.setStatus("section is empty", .{});
        return;
    }
    app.arr_visual_anchor = lo / app.arr_grid.ticks();
    app.arr_cursor_bar = (hi - 1) / app.arr_grid.ticks();
    app.arr_visual_lane_anchor = null;
    app.modal.mode = .visual;
    app.setStatus("section: {s}", .{sections[current].name});
}

/// `z`/`Z`: enlarge/compact horizontal cells without moving bar indices.
fn zoom(app: *App, delta: i8) void {
    const tick = cursorTick(app);
    app.arr_grid = if (delta > 0) app.arr_grid.finer() else app.arr_grid.coarser();
    app.arr_cursor_bar = tick / app.arr_grid.ticks();
    app.setStatus("grid: {s}", .{app.arr_grid.label()});
}

/// Move the lane cursor by `delta`, clamped to the track list.
fn moveLane(app: *App, lane_count: usize, delta: i32) void {
    const top = @max(@as(i64, @intCast(lane_count)) - 1, 0);
    app.cursor = @intCast(std.math.clamp(@as(i64, @intCast(app.cursor)) + delta, 0, top));
}

/// Seek the playhead to the cursor bar, starting playback if stopped -
/// audition the song from the point being arranged (same bar math as
/// `:seek`, minus the 1-based parsing).
fn playFromCursor(app: *App) void {
    const p = &app.session.project;
    const tick = cursorTick(app);
    // framesAtBeat walks the tempo map; a fixed frames-per-tick lands the
    // playhead somewhere else entirely once the song changes tempo.
    _ = app.session.engine.send(.{ .seek_frames = p.framesAtBeat(ws.time_grid.tickToBeat(tick)) });
    if (!app.session.engine.uiSnapshot().playing) _ = app.session.engine.send(.play);
    app.setStatus("play from bar {d}", .{p.barAtTick(tick).bar + 1});
}

/// On a drum or slicer lane, cycle which pattern variant `enter` will
/// stamp. This is the machine's active variant - the same one the grid
/// edits and pattern mode plays - so there is only one notion of
/// "selected pattern".
fn cycleDrumVariant(app: *App, delta: i32) void {
    if (app.cursor >= app.session.racks.items.len) return;
    switch (app.session.racks.items[app.cursor].instrument) {
        .drum_machine => |*dm| {
            if (dm.variant_count <= 1) {
                app.setStatus("one pattern - create variants in the drum grid (N)", .{});
                return;
            }
            dm.cycleVariant(delta);
            app.dirty = true;
            app.setStatus("pattern {c} ({d}/{d})", .{
                DrumMachine.variantLetter(dm.variant), dm.variant + 1, dm.variant_count,
            });
        },
        .slicer => |*sl| {
            if (sl.variant_count <= 1) {
                app.setStatus("one pattern - create variants in the slicer grid (N)", .{});
                return;
            }
            sl.cycleVariant(delta);
            app.dirty = true;
            app.setStatus("pattern {c} ({d}/{d})", .{
                ws.dsp.Slicer.variantLetter(sl.variant), sl.variant + 1, sl.variant_count,
            });
        },
        else => app.setStatus("not a drum or slicer track", .{}),
    }
}

/// End a stamp session: the cursor jumps past the clip's end so the next
/// enter places the following one. Deferred from `stampClip` so the cursor
/// stays on the clip while enter is held and h/l can resize it.
fn dropStamp(app: *App) void {
    app.arr_stamp = false;
    const lane = app.session.arrangement.lane(app.cursor) orelse return;
    const clip = lane.clipAt(cursorTick(app)) orelse return;
    app.arr_cursor_bar = clip.endTick() / app.arr_grid.ticks();
}

/// Capture the cursor track's live pattern as a clip at the cursor bar and
/// open a stamp session on it (see the `arr_stamp` block in handleKey);
/// dropping that jumps the cursor to the clip's end for sequential placing.
fn stampClip(app: *App) void {
    if (app.cursor >= app.session.racks.items.len) return;
    switch (std.meta.activeTag(app.session.racks.items[app.cursor].instrument)) {
        .empty => {
            app.setStatus("empty track - insert an instrument first", .{});
            return;
        },
        // There is no live pattern to stamp - `:load` and recording
        // are what put clips on an audio lane.
        .audio => {
            app.setStatus("audio track - record or :load instead", .{});
            return;
        },
        else => {},
    }
    // Stamping may evict overlapped clips; the lane snapshot covers both.
    history.recordLane(app, @intCast(app.cursor));
    const cursor_tick = cursorTick(app);
    app.session.stampClipAtTick(app.cursor, cursor_tick) catch {
        app.setStatus("stamp failed (out of memory)", .{});
        return;
    };
    if (app.session.arrangement.lane(app.cursor)) |lane| {
        if (lane.clipAt(cursor_tick)) |clip| {
            switch (clip.content) {
                .drum => |d| app.setStatus("stamped {d}-bar clip (pat {c}) - hold: h/l length; release/esc drops", .{
                    barsSpanned(&app.session.project, clip.start_tick, clip.length_ticks), DrumMachine.variantLetter(d.variant),
                }),
                .melodic => app.setStatus("stamped {d}-bar clip - hold: h/l length; release/esc drops", .{
                    barsSpanned(&app.session.project, clip.start_tick, clip.length_ticks),
                }),
                .audio => app.setStatus("stamped audio region", .{}),
            }
            app.arr_stamp = true;
        }
    }
    // Keep song playback in sync with the edit if it's driving the transport.
    if (app.session.song_mode) app.session.rebuildSongData();
}

/// Open the melodic clip under the cursor in the piano roll, Ableton
/// style: its notes load into the pattern player as a working copy and
/// every edit writes back into the clip itself (piano.syncLinkedClip).
/// The live pattern is replaced by the loaded clip - the clip is the
/// data; the player is just the surface it's edited and played on.
fn editClip(app: *App) void {
    const lane = app.session.arrangement.lane(app.cursor) orelse return;
    const clip = lane.clipAt(cursorTick(app)) orelse return newPhrase(app);
    switch (clip.content) {
        .melodic => |m| {
            const track: u16 = @intCast(app.cursor);
            if (app.session.racks.items[track].pattern_player == null) return;
            // The load clobbers the working buffer; make it undoable.
            // Captured before the switch so a previous clip link (if the
            // buffer held another clip) is part of the snapshot.
            const pre = history.captureMelodic(app, track);
            piano.switchTo(app, track);
            if (app.view != .piano_roll) {
                // zig fmt: off
                if (pre) |p| { var e = p; e.deinit(app.allocator); }
                // zig fmt: on
                return;
            }
            history.push(app, pre);
            app.session.racks.items[track].pattern_player.?.setNotes(m.notes, m.length_beats);
            app.piano_clip_link = .{ .track = track, .start_tick = clip.start_tick };
            app.setStatus("editing clip @ bar {d} - edits land in the clip", .{app.session.project.barAtTick(clip.start_tick).bar + 1});
        },
        .drum => |d| editStepStamp(app, clip.start_tick, d),
        .audio => |audio| app.setStatus("audio region: {d} take(s); :take, :clip-gain, :clip-fade", .{audio.takeCount()}),
    }
}

/// `e` on a drum or slicer stamp: load the stamp's steps into the grid under
/// the pattern it was stamped from, and link the two so grid edits land in
/// this stamp. Other stamps own their own copies and never change; the pattern
/// slot follows the grid, which the status line says, and undo restores it.
fn editStepStamp(app: *App, start_tick: u32, stamp: ws.arrangement.Clip.Drum) void {
    const track: u16 = @intCast(app.cursor);
    const letter = DrumMachine.variantLetter(stamp.variant);
    switch (app.session.racks.items[track].instrument) {
        inline .drum_machine, .slicer => |*grid, kind| {
            if (stamp.variant >= grid.variant_count) {
                app.setStatus("stamp's pattern {c} no longer exists", .{letter});
                return;
            }
            if (kind == .drum_machine) history.recordDrum(app, track) else history.recordSlicer(app, track);
            grid.selectVariant(stamp.variant);
            grid.applyVariant(.{ .midi = stamp.midi, .step_count = stamp.step_count, .steps_per_beat = stamp.steps_per_beat });
            if (kind == .drum_machine) {
                app.drum_track = track;
                app.drum_stamp = false;
                app.view = .drum_grid;
                step_grid.clampToGrid(&app.drum_cursor[1], app.drum_grid.ticks(), grid.step_count);
            } else {
                app.slicer_track = track;
                app.view = .slicer_grid;
                app.slicer_cursor[0] = @min(app.slicer_cursor[0], grid.slice_count -| 1);
                step_grid.clampToGrid(&app.slicer_cursor[1], app.slicer_grid.ticks(), grid.step_count);
            }
        },
        else => return,
    }
    app.stamp_link = .{ .track = track, .start_tick = start_tick };
    app.setStatus("stamp @ bar {d}: edits land here and in pattern {c}, not in other stamps", .{ app.session.project.barAtTick(start_tick).bar + 1, letter });
}

/// `e` on an empty bar of a melodic track: stamp an empty clip there and
/// open it linked in the piano roll. The clip takes the live pattern's
/// length, and the grid and swing carry over because they belong to the
/// roll and the pattern, not to the notes cleared here.
fn newPhrase(app: *App) void {
    const track: u16 = @intCast(app.cursor);
    if (track >= app.session.racks.items.len or app.session.racks.items[track].pattern_player == null) {
        app.setStatus("no clip here - enter stamps one", .{});
        return;
    }
    const pre = history.captureMelodic(app, track);
    piano.switchTo(app, track);
    if (app.view != .piano_roll) {
        // zig fmt: off
        if (pre) |p| { var e = p; e.deinit(app.allocator); }
        // zig fmt: on
        return;
    }
    history.push(app, pre);
    const pp = &app.session.racks.items[track].pattern_player.?;
    pp.setNotes(&.{}, pp.length_beats);
    const tick = cursorTick(app);
    history.recordLane(app, track);
    app.session.stampClipAtTick(track, tick) catch {
        app.setStatus("new phrase failed (out of memory)", .{});
        return;
    };
    app.piano_clip_link = .{ .track = track, .start_tick = tick };
    app.setStatus("new {d}-beat phrase @ bar {d} - edits land in the clip", .{ pp.length_beats, app.session.project.barAtTick(tick).bar + 1 });
}

/// A/B loop brace: ( sets the start at the cursor bar. Setting a valid
/// region arms the loop immediately (b toggles it after).
fn setLoopStart(app: *App) void {
    const p = &app.session.project;
    p.loop_start_bar = p.barAtTick(cursorTick(app)).bar;
    if (p.loop_end_bar > p.loop_start_bar) {
        app.arr_loop_start_pending = false;
        p.loop_enabled = true;
        app.setStatus("loop: bars {d}–{d}", .{ p.loop_start_bar + 1, p.loop_end_bar });
    } else {
        app.arr_loop_start_pending = true;
        app.setStatus("loop start: bar {d} - ) sets the end", .{p.loop_start_bar + 1});
    }
    app.dirty = true;
    app.session.syncLoop();
}

/// ) sets the loop end after the cursor bar (the bar is included).
fn setLoopEnd(app: *App) void {
    const p = &app.session.project;
    p.loop_end_bar = p.barAtTick(cursorTick(app)).bar + 1;
    if (p.loop_end_bar > p.loop_start_bar) {
        app.arr_loop_start_pending = false;
        p.loop_enabled = true;
        app.setStatus("loop: bars {d}–{d}", .{ p.loop_start_bar + 1, p.loop_end_bar });
    } else {
        app.setStatus("loop end: bar {d} - ( sets the start", .{p.loop_end_bar});
    }
    app.dirty = true;
    app.session.syncLoop();
}

/// b toggles the loop on/off once a region exists.
fn toggleLoop(app: *App) void {
    const p = &app.session.project;
    if (p.loop_end_bar <= p.loop_start_bar) {
        app.setStatus("no loop region - ( and ) set one", .{});
        return;
    }
    p.loop_enabled = !p.loop_enabled;
    if (p.loop_enabled)
        app.setStatus("loop on: bars {d}–{d}", .{ p.loop_start_bar + 1, p.loop_end_bar })
    else
        app.setStatus("loop off", .{});
    app.dirty = true;
    app.session.syncLoop();
}
// zig fmt: off

// zig fmt: on

/// Shift the clip under the cursor by `delta` bars (clamped at bar 0). Clips
/// it lands on are evicted - the same overwrite rule as stamping and pasting.
fn moveClip(app: *App, delta: i32) void {
    const lane = app.session.arrangement.lane(app.cursor) orelse return;
    const cursor_tick = cursorTick(app);
    const clip = lane.clipAt(cursor_tick) orelse {
        app.setStatus("no clip here", .{});
        return;
    };
    const amount = @as(i64, delta) * app.arr_grid.ticks();
    const latest_start = max_timeline_tick - clip.length_ticks;
    const new_start: u32 = @intCast(std.math.clamp(
        @as(i64, clip.start_tick) + amount,
        0,
        latest_start,
    ));
    if (new_start == clip.start_tick) return;
    history.recordLane(app, @intCast(app.cursor));
    app.last_edit = .{ .arr_move_clip = .{ .delta = delta } };
    // By the index clipAt named, not the first covering clip - see clipIndexAt.
    const move_idx = lane.clipIndexAt(cursor_tick).?; // clipAt above proved one covers
    lane.clips.items[move_idx].start_tick = new_start;
    lane.reseat(app.allocator, move_idx) catch {
        app.setStatus("move failed (out of memory)", .{});
        return;
    };
    app.arr_cursor_bar = new_start / app.arr_grid.ticks();
    if (app.session.song_mode) app.session.rebuildSongData();
    app.setStatus("clip → bar {d}", .{app.session.project.barAtTick(new_start).bar + 1});
}

/// `+`/`-`: edge-resize the clip under the cursor by `delta` bars (count-
/// scaled, like `<`/`>`), clamped to a minimum of 1 bar. Growing evicts
/// whatever clips the new span now overlaps - the same eviction rule
/// `moveClip`/stamp/paste already follow. A clip's own content loops to fill
/// whatever span it's given (Session.rebuildSongData for melodic clips,
/// DrumMachine.fireSongStep for drum clips), so growing a short pattern is
/// exactly how it repeats across a longer phrase.
fn resizeClip(app: *App, delta: i32) void {
    const lane = app.session.arrangement.lane(app.cursor) orelse return;
    const cursor_tick = cursorTick(app);
    const clip = lane.clipAt(cursor_tick) orelse {
        app.setStatus("no clip here", .{});
        return;
    };
    const amount = @as(i64, delta) * app.arr_grid.ticks();
    const new_len: u32 = @intCast(std.math.clamp(
        @as(i64, clip.length_ticks) + amount,
        1,
        max_timeline_tick - clip.start_tick,
    ));
    if (new_len == clip.length_ticks) return;
    const clip_start = clip.start_tick;
    history.recordLane(app, @intCast(app.cursor));
    app.last_edit = .{ .arr_resize_clip = .{ .delta = delta } };
    const resize_idx = lane.clipIndexAt(cursor_tick).?; // clipAt above proved one covers
    lane.clips.items[resize_idx].length_ticks = new_len;
    lane.reseat(app.allocator, resize_idx) catch {
        app.setStatus("resize failed (out of memory)", .{});
        return;
    };
    if (app.session.song_mode) app.session.rebuildSongData();
    app.setStatus("clip length: {d} bar(s)", .{barsSpanned(&app.session.project, clip_start, new_len)});
}

/// `x`: cut just the bar under the cursor out of whatever clip covers it -
/// trims or splits the clip so the rest of it survives (see
/// `Lane.cutRange`), instead of deleting the whole thing.
/// Divide the clip under the cursor at the cursor, keeping every tick of it.
fn splitClip(app: *App) void {
    const lane = app.session.arrangement.lane(app.cursor) orelse return;
    const cursor_tick = cursorTick(app);
    // A clip that starts or ends here is already divided at this point, so
    // check before recording undo rather than logging a no-op entry.
    const crosses = for (lane.clips.items) |c| {
        if (c.start_tick < cursor_tick and c.endTick() > cursor_tick) break true;
    } else false;
    if (!crosses) {
        app.setStatus("no clip to split here", .{});
        return;
    }
    history.recordLane(app, @intCast(app.cursor));
    _ = lane.splitAt(app.allocator, cursor_tick, audioCursor(app)) catch {
        app.setStatus("split failed (out of memory)", .{});
        return;
    };
    app.dirty = true;
    // arr_cursor_bar counts grid cells, not bars - ask the project which bar
    // the cursor tick actually sits in.
    app.setStatus("split at bar {d}", .{app.session.project.barAtTick(cursor_tick).bar + 1});
    if (app.session.song_mode) app.session.rebuildSongData();
}

fn deleteClip(app: *App) void {
    const lane = app.session.arrangement.lane(app.cursor) orelse return;
    const cursor_tick = cursorTick(app);
    if (lane.clipAt(cursor_tick) == null) {
        app.setStatus("no clip here", .{});
        return;
    }
    history.recordLane(app, @intCast(app.cursor));
    lane.cutRange(app.allocator, cursor_tick, cursor_tick +| app.arr_grid.ticks(), audioCursor(app)) catch {
        app.setStatus("cut failed (out of memory)", .{});
        return;
    };
    app.setStatus("cut bar {d}", .{app.session.project.barAtTick(cursor_tick).bar + 1});
    if (app.session.song_mode) app.session.rebuildSongData();
}

/// Bar at column `x`, or null if `x` falls in the lane-name gutter. Mirrors
/// views/arrangement.zig's `gutter`/`App.arrCellWidth()` - each bar column
/// is a 1-char separator plus the current-width content cell.
fn barAt(scroll_bar: u32, x: usize, cw: usize) ?u32 {
    if (x < gutter) return null;
    const col: u32 = @intCast((x - gutter) / cw);
    return scroll_bar + col;
}

/// Click a cell to move the (lane, bar) cursor there - no auto-stamp;
/// stamping a clip stays a deliberate `enter`. Press on a cell covered by a
/// clip starts tracking a drag; each motion event feeds the incremental bar
/// delta into the existing `moveClip`. **Right**-click cuts whatever clip
/// covers the clicked bar instead (reusing `deleteClip`, same as `x`) - no
/// drag tracking starts for it. Scroll moves the bar cursor, or - over the
/// lane-name gutter - the lane cursor, regardless of which row the mouse
/// sits on. **Shift**+scroll moves lanes from anywhere; **Ctrl**+scroll over
/// timeline jumps whole bars. **Shift**+drag leaves a clone at the source;
/// **Ctrl**+drag resizes the clip's right edge instead of moving it.
pub fn handleMouse(app: *App, ev: modal_mod.MouseEvent, row: usize, cols: u16) void {
    _ = cols; // column count is derived from scroll + cell width, not terminal-width-dependent
    const lane_count = app.session.project.tracks.items.len;
    const cw = app.arrCellWidth();

    switch (ev.kind) {
        // zig fmt: off
        .scroll_up => { if (ev.shift or ev.x < gutter) moveLane(app, lane_count, -1) else if (ev.ctrl) jumpBar(app, -1) else moveBar(app, -1); return; },
        .scroll_down => { if (ev.shift or ev.x < gutter) moveLane(app, lane_count, 1) else if (ev.ctrl) jumpBar(app, 1) else moveBar(app, 1); return; },
        // zig fmt: on
        // A drag and its release belong to the lane the press picked, not to
        // whatever row the pointer has since wandered onto, so they run
        // before the row guards below. A release those guards swallowed left
        // the clone/resize flags armed, and the next plain drag cloned.
        .drag => return dragClip(app, ev, cw),
        .release => {
            app.arr_drag_bar = null;
            app.arr_drag_resize = false;
            app.arr_drag_clone = false;
            app.arr_drag_clone_done = false;
            return;
        },
        else => {},
    }

    if (row < 2) return; // title / bar-ruler rows - see views/arrangement.zig
    // Offset by the vertical scroll drawArrangement clamped last frame -
    // row 2 is the *first visible* lane, not lane 0, once the lane list
    // scrolls (see App.arr_scroll_lane).
    const lane = app.arr_scroll_lane + (row - 2);
    if (lane >= lane_count) return;

    switch (ev.kind) {
        .press => {
            app.cursor = lane;
            if (barAt(app.arr_scroll_bar, ev.x, cw)) |bar| app.arr_cursor_bar = bar;
            if (ev.button == .right) {
                deleteClip(app);
                return;
            }
            const has_clip = if (app.session.arrangement.lane(lane)) |l|
                l.clipAt(cursorTick(app)) != null
            else
                false;
            app.arr_drag_bar = if (has_clip) app.arr_cursor_bar else null;
            app.arr_drag_resize = has_clip and ev.ctrl;
            app.arr_drag_clone = has_clip and ev.shift and !ev.ctrl;
            app.arr_drag_clone_done = false;
        },
        else => {},
    }
}

/// One motion event of an in-flight clip drag. Everything here acts on
/// `app.cursor` - the lane the press picked - the same lane `moveClip` and
/// `resizeClip` read; the clone arm used to resolve the lane from the
/// pointer's current row instead, so a drag that strayed one row up cloned
/// the neighbouring lane's clip.
fn dragClip(app: *App, ev: modal_mod.MouseEvent, cw: usize) void {
    const last = app.arr_drag_bar orelse return;
    const new_bar = barAt(app.arr_scroll_bar, ev.x, cw) orelse return;
    if (new_bar == last) return;
    app.arr_cursor_bar = last;
    const delta: i32 = @as(i32, @intCast(new_bar)) - @as(i32, @intCast(last));
    if (app.arr_drag_resize) {
        resizeClip(app, delta);
        app.arr_drag_bar = new_bar;
    } else if (app.arr_drag_clone and !app.arr_drag_clone_done) {
        const lane_ptr = app.session.arrangement.lane(app.cursor) orelse return;
        const source_tick = cursorTick(app);
        var clone = (lane_ptr.clipAt(source_tick) orelse return).dupe(app.allocator) catch {
            app.setStatus("clone failed (out of memory)", .{});
            return;
        };
        moveClip(app, delta);
        clone.start_tick = source_tick;
        lane_ptr.place(app.allocator, clone) catch {
            clone.deinit(app.allocator);
            app.setStatus("clone failed (out of memory)", .{});
            return;
        };
        app.arr_drag_clone_done = true;
        app.arr_drag_bar = app.arr_cursor_bar;
        if (app.session.song_mode) app.session.rebuildSongData();
    } else {
        moveClip(app, delta);
        app.arr_drag_bar = app.arr_cursor_bar;
    }
}
