//! Preset-picker input and list building. Both frontends share
//! `buildDisplayRows` for drawing and hit-testing. On a drum track, `f`
//! opens whole kits from the grid and single hits from the pad browser.
//!
//! `/` narrows the list live with the same fuzzy rule `/` search uses
//! everywhere else, matched against a preset's name, category, any genre
//! tag, and its author ("wstudio" for factory content, "user" for saved
//! presets). Single hits match only their kit-padname label.

const std = @import("std");
const ws = @import("wstudio");
const modal_mod = ws.input;
const App = @import("../app.zig").App;
const fuzzy = @import("../fuzzy.zig");
const user_presets = @import("../user_presets.zig");
const user_drum_kits = @import("../user_drum_kits.zig");
const history = @import("../history.zig");

pub const Kind = enum {
    synth,
    drum,
    drum_hit,
    soundfont,
    acoustic,

    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .synth => "SYNTH PRESETS",
            .drum => "DRUM KITS",
            .drum_hit => "FACTORY DRUMS",
            .soundfont => "SOUNDFONT PRESETS",
            .acoustic => "ACOUSTIC BANKS",
        };
    }
};

const factory_author = "wstudio";
const user_author = "user";

/// One selectable list entry, unified across the three backing tables
/// (user presets / factory presets / kit variants) so the render, key and
/// mouse layers never re-branch on where a row came from.
pub const Entry = struct {
    name: []const u8,
    category: []const u8,
    /// Factory tables carry "wstudio" at index 0 + genre tags after it
    /// (display skips index 0, matching commands.zig's writeGenres); user
    /// presets have none.
    tags: []const []const u8,
    author: []const u8,
    /// MIDI program number, `.soundfont` kind only - a plain number rather
    /// than pre-formatted text so the render layers can format it at draw
    /// time from a loop-local buffer, matching every other per-row scratch
    /// buffer in this codebase instead of needing storage that outlives
    /// `buildDisplayRows` (unlike the bank *headers*, which are read by the
    /// caller after that call returns - see `App.soundfont_picker_bank_headers`).
    program: ?u16 = null,
    source: union(enum) { user: usize, factory: usize, kit: usize, hit: usize, soundfont: usize, library: ws.dsp.builtin_library.Id },
};

pub const DisplayRow = union(enum) {
    header: []const u8,
    entry: Entry,
};

/// Fixed row-buffer cap: every factory preset (~70) plus one header per
/// category plus a generous allowance for user-saved presets. Saves past
/// the cap simply don't list (the `:synth-preset <name>` path still reaches
/// them) rather than growing an allocation per frame.
pub const max_display_rows = @max(224, ws.dsp.drum_kit.hits.len + ws.dsp.drum_kit.variants.len);

/// The `/` filter narrowing the list right now: the modal search buffer
/// while it's being typed (live narrowing), else the last submitted
/// pattern. Mirrors how the tracks view treats the search register, minus
/// the global n/N repeat, which makes no sense for a filter.
pub fn activeFilter(app: *App) []const u8 {
    return app.pickerFilterText(.preset_picker, &app.preset_filter_buf, app.preset_filter_len);
}

/// Writes the genre tags in `tags` joined by "/" (everything past the
/// always-present "wstudio" author tag at index 0). Writes nothing if there
/// are no genre tags (e.g. the "init" preset). Shared by the TUI preset
/// picker (unwrapped) and the `:synth-preset`/`:drum-kit` status line
/// (wrapped in its own " (...)").
pub fn writeGenreTags(w: *std.Io.Writer, tags: []const []const u8) std.Io.Writer.Error!void {
    if (tags.len <= 1) return;
    for (tags[1..], 0..) |t, i| {
        if (i > 0) try w.writeAll("/");
        try w.writeAll(t);
    }
}

fn entryMatches(e: Entry, filter: []const u8) bool {
    if (filter.len == 0) return true;
    if (fuzzy.matches(filter, e.name)) return true;
    if (fuzzy.matches(filter, e.category)) return true;
    if (fuzzy.matches(filter, e.author)) return true;
    for (e.tags) |t| {
        if (fuzzy.matches(filter, t)) return true;
    }
    if (e.program) |program| {
        var pbuf: [8]u8 = undefined;
        const s = std.fmt.bufPrint(&pbuf, "{d}", .{program}) catch return false;
        if (fuzzy.matches(filter, s)) return true;
    }
    return false;
}

/// The filtered list as printed: synth presets grouped under category
/// headers ("saved" first for user presets, then each factory category in
/// first-appearance order); drum kits the same "saved" header for user
/// kits, then factory variants flat (each variant is already its own
/// category, so a header there would just double every row).
pub fn buildDisplayRows(app: *App, buf: *[max_display_rows]DisplayRow) []DisplayRow {
    const filter = activeFilter(app);
    var n: usize = 0;
    switch (app.preset_picker_kind) {
        .synth => {
            var wrote_header = false;
            for (app.user_synth_presets.items, 0..) |p, i| {
                const e: Entry = .{
                    // zig fmt: off
                    .name = p.name, .category = "saved", .tags = &.{},
                    .author = user_author, .source = .{ .user = i },
                    // zig fmt: on
                };
                if (!entryMatches(e, filter)) continue;
                if (!wrote_header) {
                    if (n >= buf.len) return buf[0..n];
                    buf[n] = .{ .header = "saved" };
                    n += 1;
                    wrote_header = true;
                }
                if (n >= buf.len) return buf[0..n];
                buf[n] = .{ .entry = e };
                n += 1;
            }
            // Distinct factory categories in first-appearance order; the
            // table itself interleaves them (presets were appended by
            // genre round, not by role).
            var cats: [16][]const u8 = undefined;
            var cat_count: usize = 0;
            outer: for (ws.dsp.synth_presets.presets) |p| {
                for (cats[0..cat_count]) |c| {
                    if (std.mem.eql(u8, c, p.category)) continue :outer;
                }
                if (cat_count >= cats.len) break;
                cats[cat_count] = p.category;
                cat_count += 1;
            }
            for (cats[0..cat_count]) |cat| {
                wrote_header = false;
                for (ws.dsp.synth_presets.presets, 0..) |p, i| {
                    if (!std.mem.eql(u8, p.category, cat)) continue;
                    const e: Entry = .{
                        // zig fmt: off
                        .name = p.name, .category = p.category, .tags = p.tags,
                        .author = factory_author, .source = .{ .factory = i },
                        // zig fmt: on
                    };
                    if (!entryMatches(e, filter)) continue;
                    if (!wrote_header) {
                        if (n >= buf.len) return buf[0..n];
                        buf[n] = .{ .header = cat };
                        n += 1;
                        wrote_header = true;
                    }
                    if (n >= buf.len) return buf[0..n];
                    buf[n] = .{ .entry = e };
                    n += 1;
                }
            }
        },
        .drum => {
            var wrote_header = false;
            for (app.user_drum_kits.items, 0..) |k, i| {
                const e: Entry = .{
                    // zig fmt: off
                    .name = k.name, .category = "saved", .tags = &.{},
                    .author = user_author, .source = .{ .user = i },
                    // zig fmt: on
                };
                if (!entryMatches(e, filter)) continue;
                if (!wrote_header) {
                    if (n >= buf.len) return buf[0..n];
                    buf[n] = .{ .header = "saved" };
                    n += 1;
                    wrote_header = true;
                }
                if (n >= buf.len) return buf[0..n];
                buf[n] = .{ .entry = e };
                n += 1;
            }
            for (ws.dsp.drum_kit.variants, 0..) |v, i| {
                const e: Entry = .{
                    // zig fmt: off
                    .name = if (std.mem.eql(u8, v.name, "init")) "init (empty)" else v.name,
                    .category = v.category, .tags = v.tags,
                    .author = factory_author, .source = .{ .kit = i },
                    // zig fmt: on
                };
                if (!entryMatches(e, filter)) continue;
                if (n >= buf.len) return buf[0..n];
                buf[n] = .{ .entry = e };
                n += 1;
            }
        },
        .drum_hit => {
            var last: ?*const ws.dsp.drum_kit.KitVariant = null;
            for (&ws.dsp.drum_kit.hits, 0..) |*hit, i| {
                if (!fuzzy.matches(filter, hit.name)) continue;
                if (hit.kit != last) {
                    buf[n] = .{ .header = hit.kit.name };
                    n += 1;
                    last = hit.kit;
                }
                buf[n] = .{ .entry = .{
                    .name = hit.name,
                    .category = hit.kit.name,
                    .tags = &.{},
                    .author = factory_author,
                    .source = .{ .hit = i },
                } };
                n += 1;
            }
        },
        .acoustic => {
            var wrote_header = false;
            for (std.enums.values(ws.dsp.builtin_library.Id)) |id| {
                const e: Entry = .{
                    // zig fmt: off
                    .name = id.label(), .category = "bundled acoustic", .tags = id.pack().tags(),
                    .author = id.pack().author(), .source = .{ .library = id },
                    // zig fmt: on
                };
                if (!entryMatches(e, filter)) continue;
                if (!wrote_header) {
                    if (n >= buf.len) return buf[0..n];
                    buf[n] = .{ .header = "bundled library" };
                    n += 1;
                    wrote_header = true;
                }
                if (n >= buf.len) return buf[0..n];
                buf[n] = .{ .entry = e };
                n += 1;
            }
        },
        .soundfont => {
            const sf = targetSoundfont(app) orelse return buf[0..0];
            const font = sf.font orelse return buf[0..0];

            // Distinct banks in first-appearance order, same 16-bucket cap
            // (and same reason - a real font's presets aren't pre-grouped,
            // see dsp/soundfont.zig's SoundFont.presets doc comment) the
            // synth branch above uses for its own category list.
            var banks: [16]u16 = undefined;
            var bank_count: usize = 0;
            outer: for (font.presets) |p| {
                for (banks[0..bank_count]) |b| {
                    if (b == p.bank) continue :outer;
                }
                if (bank_count >= banks.len) break;
                banks[bank_count] = p.bank;
                bank_count += 1;
            }
            for (banks[0..bank_count], 0..) |bank, bi| {
                const header = std.fmt.bufPrint(&app.soundfont_picker_bank_headers[bi], "Bank {d}", .{bank}) catch "Bank";
                var wrote_header = false;
                // Entry names must borrow the preset's inline name storage,
                // not a by-value loop capture that dies when this returns.
                for (font.presets, 0..) |*p, i| {
                    if (p.bank != bank) continue;
                    const e: Entry = .{
                        // zig fmt: off
                        .name = p.trimmedName(), .category = header, .tags = &.{},
                        .author = "", .program = p.program, .source = .{ .soundfont = i },
                        // zig fmt: on
                    };
                    if (!entryMatches(e, filter)) continue;
                    if (!wrote_header) {
                        if (n >= buf.len) return buf[0..n];
                        buf[n] = .{ .header = header };
                        n += 1;
                        wrote_header = true;
                    }
                    if (n >= buf.len) return buf[0..n];
                    buf[n] = .{ .entry = e };
                    n += 1;
                }
            }
        },
    }
    return buf[0..n];
}

pub fn entryCountOf(rows: []const DisplayRow) usize {
    var n: usize = 0;
    for (rows) |r| {
        if (r == .entry) n += 1;
    }
    return n;
}

fn entryCount(app: *App) usize {
    var buf: [max_display_rows]DisplayRow = undefined;
    return entryCountOf(buildDisplayRows(app, &buf));
}

/// Open the picker over `track`'s presets. The filter starts clean each
/// time (a stale narrowing from the last visit would look like missing
/// presets). Closing returns to whichever view opened the picker - `f` in an
/// instrument editor stays in that editor rather than dumping you out to the
/// tracks view (the `preset_picker` guard keeps a re-open from parking the
/// picker as its own return view, which `close` could never leave).
pub fn open(app: *App, kind: Kind, track: u16) void {
    app.preset_picker_kind = kind;
    app.preset_picker_track = track;
    if (app.view != .preset_picker) app.preset_picker_return = app.view;
    app.preset_picker_cursor = 0;
    app.preset_picker_scroll = 0;
    app.preset_filter_len = 0;
    app.preset_audition_active = false;
    if (app.preset_audition_original_fx) |*fx| fx.deinit(app.allocator);
    app.preset_audition_original_fx = null;
    if (kind == .synth) {
        if (targetSynth(app)) |s| {
            app.preset_audition_original = s.toPatch();
            const rack = app.session.racks.items[track];
            app.preset_audition_original_fx = rack.fx.dupe(app.allocator, app.session.project.sample_rate) catch null;
        }
    }
    app.view = .preset_picker;
}

/// Open the picker for whatever instrument `track` holds, picking the kind
/// from the rack rather than from which editor happened to be open. A synth
/// preset now carries the whole rack (patch + ordered FX chain), so the
/// natural place to reach for one is the track itself, not a pane three
/// keys deep inside it - `f` in the tracks view lands here.
pub fn openForTrack(app: *App, track: u16) void {
    if (track >= app.session.racks.items.len) return;
    const kind: Kind = switch (app.session.racks.items[track].instrument) {
        .poly_synth => .synth,
        .drum_machine => .drum,
        .soundfont => .soundfont,
        .acoustic => .acoustic,
        // Sampler and slicer presets would be their loaded audio, and a
        // CLAP plugin keeps its own preset system behind its own state
        // blob; neither has a table to browse here.
        else => {
            app.setStatus("track {d} has no presets to browse", .{track + 1});
            return;
        },
    };
    open(app, kind, track);
}

/// Put the rack back to what the picker opened on, undoing whatever `a`
/// auditioned. Escaping the picker is one caller; accepting an entry is the
/// other, which needs the original back before it snapshots for undo -
/// otherwise undo would restore the preview instead of the sound the user
/// came in with.
fn restoreAudition(app: *App) void {
    if (!app.preset_audition_active) return;
    if (targetSynth(app)) |s| {
        s.applyPatch(app.preset_audition_original);
        if (app.preset_audition_original_fx) |fx| {
            const rack = app.session.racks.items[app.preset_picker_track];
            const displaced = rack.fx;
            rack.fx = fx;
            app.preset_audition_original_fx = null;
            app.session.syncTrackChain(app.preset_picker_track, rack);
            app.session.retireFxChain(displaced);
        }
    }
    app.preset_audition_active = false;
}

pub fn close(app: *App) void {
    if (app.preset_picker_kind == .drum_hit) {
        _ = app.session.engine.send(.preview_stop);
        app.status_len = 0;
    }
    restoreAudition(app);
    app.view = app.preset_picker_return;
}

fn moveCursor(app: *App, delta: i32) void {
    const count = entryCount(app);
    if (count == 0) return;
    const cur: i64 = @intCast(@min(app.preset_picker_cursor, count - 1));
    app.preset_picker_cursor = @intCast(std.math.clamp(cur + delta, 0, @as(i64, @intCast(count - 1))));
}

/// Jump to the first preset in the previous/next displayed section. The
/// synth library is deliberately grouped by sound role, so this makes the
/// unfiltered 100-preset list browsable without forcing a search term.
fn jumpSection(app: *App, direction: i32) void {
    var buf: [max_display_rows]DisplayRow = undefined;
    const rows = buildDisplayRows(app, &buf);
    var starts: [32]usize = undefined;
    var start_count: usize = 0;
    var ordinal: usize = 0;
    var after_header = false;
    for (rows) |row| switch (row) {
        .header => after_header = true,
        .entry => {
            if (after_header and start_count < starts.len) {
                starts[start_count] = ordinal;
                start_count += 1;
            }
            after_header = false;
            ordinal += 1;
        },
    };
    if (start_count == 0) return;

    const cursor = @min(app.preset_picker_cursor, ordinal -| 1);
    var section: usize = 0;
    while (section + 1 < start_count and starts[section + 1] <= cursor) section += 1;
    if (direction > 0) {
        app.preset_picker_cursor = starts[@min(section + 1, start_count - 1)];
    } else if (cursor > starts[section]) {
        app.preset_picker_cursor = starts[section];
    } else if (section > 0) {
        app.preset_picker_cursor = starts[section - 1];
    }
}

/// j/k move, J/K page, `[`/`]` jump sections, g/G jump to ends,
/// enter/space apply. Tab loads a factory hit and advances one pad.
/// For synth presets, `a` applies the highlighted patch
/// temporarily and sounds C3; cancel restores the pre-picker patch. `/` is
/// routed to the modal search prompt by App.handleKey before this runs.
pub fn handleKey(app: *App, key: modal_mod.Key) void {
    switch (key) {
        .escape => close(app),
        .enter => applySelected(app),
        .tab => if (app.preset_picker_kind == .drum_hit) applyEntry(app, .next_pad),
        .char => |c| switch (c) {
            'q' => close(app),
            'f' => if (app.preset_picker_kind == .drum_hit) close(app),
            'j' => moveCursor(app, 1),
            'k' => moveCursor(app, -1),
            'J' => moveCursor(app, 10),
            'K' => moveCursor(app, -10),
            ']' => jumpSection(app, 1),
            '[' => jumpSection(app, -1),
            'g' => app.preset_picker_cursor = 0,
            'G' => app.preset_picker_cursor = entryCount(app) -| 1,
            'a' => auditionSelected(app),
            'd' => deleteSelected(app),
            ' ' => applySelected(app),
            else => {},
        },
        else => {},
    }
}

pub fn selectSoundfontPreset(app: *App, track: u16, sf: *ws.dsp.SoundfontPlayer, index: usize) void {
    if (index == sf.preset_index) return;
    history.recordParamSet(app, track, 3);
    sf.selectPresetIndex(index);
}

pub fn loadLibrary(app: *App, track: u16, id: ws.dsp.builtin_library.Id) bool {
    if (track >= app.session.racks.items.len or app.session.racks.items[track].instrument != .acoustic) return false;
    const sf = &app.session.racks.items[track].instrument.acoustic;
    if (sf.builtin == id and sf.font != null) return true;
    const old = sf.replaceBuiltin(app.io, id) catch |err| {
        app.setStatus("library: {s}", .{@errorName(err)});
        return false;
    };
    history.push(app, .{ .sample_bank = .{ .track = track, .bank = old } });
    return true;
}

pub fn auditionSelected(app: *App) void {
    var buf: [max_display_rows]DisplayRow = undefined;
    const chosen = selectedEntry(buildDisplayRows(app, &buf), app.preset_picker_cursor) orelse return;
    if (chosen.source == .hit) {
        const preview = &app.session.engine.preview;
        const pad = ws.dsp.drum_kit.hits[chosen.source.hit].render(preview.allocator, preview.sample_rate) catch |e| {
            app.setStatus("audition: {s}", .{@errorName(e)});
            return;
        };
        preview.replacePad(pad);
        _ = app.session.engine.send(.preview_play);
        app.setStatus("audition: {s}", .{chosen.name});
        return;
    }
    // Soundfont preset switches are already immediate-commit everywhere
    // else in the editor (PREV/NEXT, h/l) - unlike a synth patch there's no
    // "temporary preview, revert on cancel" state worth adding here, so
    // audition is just select + play, same as pressing enter minus closing
    // the picker.
    if (chosen.source == .soundfont) {
        const sf = targetSoundfont(app) orelse return;
        selectSoundfontPreset(app, app.preset_picker_track, sf, chosen.source.soundfont);
        app.playNote(app.preset_picker_track, app.piano_cursor_pitch, app.now_ns);
        app.setStatus("audition: {s}", .{chosen.name});
        return;
    }
    if (chosen.source == .library) {
        if (!loadLibrary(app, app.preset_picker_track, chosen.source.library)) return;
        app.playNote(app.preset_picker_track, app.piano_cursor_pitch, app.now_ns);
        app.setStatus("audition: {s}", .{chosen.name});
        return;
    }
    if (app.preset_picker_kind != .synth) return;
    switch (chosen.source) {
        .user => |i| if (!applyUserPreset(app, &app.user_synth_presets.items[i])) return,
        .factory => |i| if (!applyFactoryPreset(app, ws.dsp.synth_presets.presets[i])) return,
        .kit, .hit, .soundfont, .library => return,
    }
    app.preset_audition_active = true;
    app.playNote(app.preset_picker_track, 48, app.now_ns);
    app.setStatus("audition: {s}  C3", .{chosen.name});
}

/// Click an entry row to select + apply it (headers ignore the click);
/// scroll moves selection, Ctrl ten entries - same shape as other pickers'
/// handlers. Row math mirrors views/preset_picker.zig's layout: title(1) +
/// blank(1) preamble, then the display rows offset by the scroll.
pub fn handleMouse(app: *App, ev: modal_mod.MouseEvent, row: usize) void {
    switch (ev.kind) {
        .press => {
            if (row < 2) return;
            var buf: [max_display_rows]DisplayRow = undefined;
            const rows_list = buildDisplayRows(app, &buf);
            const idx = app.preset_picker_scroll + (row - 2);
            if (idx >= rows_list.len) return;
            var n: usize = 0;
            for (rows_list, 0..) |r, ri| switch (r) {
                .entry => {
                    if (ri == idx) {
                        app.clickPresetPickerItem(n, app.now_ns);
                        return;
                    }
                    n += 1;
                },
                .header => if (ri == idx) return,
            };
        },
        .scroll_up => moveCursor(app, if (ev.ctrl) -10 else -1),
        .scroll_down => moveCursor(app, if (ev.ctrl) 10 else 1),
        else => {},
    }
}

fn targetSynth(app: *App) ?*ws.dsp.PolySynth {
    if (app.preset_picker_track >= app.session.racks.items.len) return null;
    return switch (app.session.racks.items[app.preset_picker_track].instrument) {
        .poly_synth => |*s| s,
        else => null,
    };
}

fn applyFactoryPreset(app: *App, preset: ws.dsp.synth_presets.Preset) bool {
    if (app.preset_picker_track >= app.session.racks.items.len) return false;
    const rack = app.session.racks.items[app.preset_picker_track];
    const displaced = ws.persist.applySynthPreset(app.allocator, rack, preset, app.session.project.sample_rate) catch |e| {
        app.setStatus("synth preset: {s}", .{@errorName(e)});
        return false;
    };
    app.session.syncTrackChain(app.preset_picker_track, rack);
    app.session.retireFxChain(displaced);
    return true;
}

fn applyUserPreset(app: *App, preset: *const user_presets.UserPreset) bool {
    if (app.preset_picker_track >= app.session.racks.items.len) return false;
    const rack = app.session.racks.items[app.preset_picker_track];
    const displaced = user_presets.apply(app.allocator, rack, preset, app.session.project.sample_rate) catch |e| {
        app.setStatus("synth preset: {s}", .{@errorName(e)});
        return false;
    };
    app.session.syncTrackChain(app.preset_picker_track, rack);
    app.session.retireFxChain(displaced);
    return true;
}

fn targetDrum(app: *App) ?*ws.dsp.DrumMachine {
    if (app.preset_picker_track >= app.session.racks.items.len) return null;
    return switch (app.session.racks.items[app.preset_picker_track].instrument) {
        .drum_machine => |*dm| dm,
        else => null,
    };
}

fn targetSoundfont(app: *App) ?*ws.dsp.SoundfontPlayer {
    if (app.preset_picker_track >= app.session.racks.items.len) return null;
    return switch (app.session.racks.items[app.preset_picker_track].instrument) {
        .soundfont, .acoustic => |*s| s,
        else => null,
    };
}

/// The entry the cursor sits on within the filtered rows, if any.
fn selectedEntry(rows_list: []const DisplayRow, cursor: usize) ?Entry {
    var n: usize = 0;
    for (rows_list) |r| switch (r) {
        .entry => |e| {
            if (n == cursor) return e;
            n += 1;
        },
        .header => {},
    };
    return null;
}

/// d: delete the highlighted user-saved preset/kit, from the list and from
/// its config file (same key the file browser's bookmark list uses).
/// Factory content refuses. The picker stays open so several stale saves
/// can go in one visit.
fn deleteSelected(app: *App) void {
    var buf: [max_display_rows]DisplayRow = undefined;
    const rows_list = buildDisplayRows(app, &buf);
    const chosen = selectedEntry(rows_list, app.preset_picker_cursor) orelse return;
    if (chosen.source != .user) {
        app.setStatus("only saved presets/kits can be deleted", .{});
        return;
    }
    // The status line needs the name after remove() has freed it.
    var name_buf: [64]u8 = undefined;
    const shown_len = @min(chosen.name.len, name_buf.len);
    @memcpy(name_buf[0..shown_len], chosen.name[0..shown_len]);
    switch (app.preset_picker_kind) {
        .synth => _ = user_presets.remove(app.allocator, app.io, &app.user_synth_presets, chosen.name) catch |e| {
            app.setStatus("delete: {s}", .{@errorName(e)});
            return;
        },
        .drum => _ = user_drum_kits.remove(app.allocator, app.io, &app.user_drum_kits, chosen.name) catch |e| {
            app.setStatus("delete: {s}", .{@errorName(e)});
            return;
        },
        .drum_hit, .soundfont, .acoustic => unreachable,
    }
    app.preset_picker_cursor = @min(app.preset_picker_cursor, entryCount(app) -| 1);
    app.setStatus("deleted preset: {s}", .{name_buf[0..shown_len]});
}

/// Apply the highlighted entry to the picker's target track - the same
/// paths `:synth-preset`/`:drum-kit` take (PolySynth.applyPatch /
/// DrumMachine.loadKitVariant/applyPadTune), then bounce back to the
/// opening view. An apply error keeps the picker open with the error in the
/// status row.
pub fn applySelected(app: *App) void {
    applyEntry(app, .close);
}

fn applyEntry(app: *App, after: enum { close, next_pad }) void {
    var buf: [max_display_rows]DisplayRow = undefined;
    const rows_list = buildDisplayRows(app, &buf);
    const chosen = selectedEntry(rows_list, app.preset_picker_cursor) orelse return;

    switch (chosen.source) {
        .user => |i| switch (app.preset_picker_kind) {
            .synth => {
                restoreAudition(app);
                var backup = history.captureTrackKindSwap(app, app.preset_picker_track) orelse {
                    app.setStatus("synth preset: out of memory", .{});
                    return;
                };
                if (!applyUserPreset(app, &app.user_synth_presets.items[i])) {
                    backup.deinit(app.allocator);
                    return;
                }
                history.push(app, backup);
                app.setStatus("synth preset: {s} (saved)", .{chosen.name});
            },
            .drum => {
                const dm = targetDrum(app) orelse return;
                const backup = history.captureTrackKindSwap(app, app.preset_picker_track) orelse {
                    app.setStatus("drum kit: out of memory", .{});
                    return;
                };
                dm.applyPadTune(&app.user_drum_kits.items[i].pads);
                history.push(app, backup);
                app.setStatus("drum kit: {s} (saved)", .{chosen.name});
            },
            .drum_hit, .soundfont, .acoustic => unreachable,
        },
        .factory => |i| {
            restoreAudition(app);
            var backup = history.captureTrackKindSwap(app, app.preset_picker_track) orelse {
                app.setStatus("synth preset: out of memory", .{});
                return;
            };
            if (!applyFactoryPreset(app, ws.dsp.synth_presets.presets[i])) {
                backup.deinit(app.allocator);
                return;
            }
            history.push(app, backup);
            app.setStatus("synth preset: {s}", .{chosen.name});
        },
        .kit, .hit => |i| {
            const dm = targetDrum(app) orelse return;
            const pad = if (chosen.source == .hit) app.browser_purpose.load_pad else null;
            var backup = history.captureTrackKindSwap(app, app.preset_picker_track) orelse {
                app.setStatus("drum-kit: out of memory", .{});
                return;
            };
            const result = if (pad) |idx|
                dm.loadFactoryHit(idx, ws.dsp.drum_kit.hits[i])
            else
                dm.loadKitVariant(&ws.dsp.drum_kit.variants[i]);
            result catch |e| {
                backup.deinit(app.allocator);
                app.setStatus("drum-kit: {s}", .{@errorName(e)});
                return;
            };
            history.push(app, backup);
            if (pad) |idx|
                app.setStatus("pad {d} loaded: {s}", .{ idx + 1, chosen.name })
            else if (app.preset_picker_return == .sampler_editor)
                app.setStatus("{s}  p steps", .{chosen.name})
            else
                app.setStatus("drum kit: {s}", .{chosen.name});
        },
        .soundfont => |i| {
            const sf = targetSoundfont(app) orelse return;
            selectSoundfontPreset(app, app.preset_picker_track, sf, i);
            if (sf.presetBankProgram()) |bp| {
                app.setStatus("soundfont preset: {s}  bank {d} prog {d}", .{ chosen.name, bp.bank, bp.program });
            } else {
                app.setStatus("soundfont preset: {s}", .{chosen.name});
            }
        },
        .library => |id| {
            if (!loadLibrary(app, app.preset_picker_track, id)) return;
            app.setStatus("library: {s}", .{id.label()});
        },
    }
    app.dirty = true;
    if (app.preset_audition_original_fx) |*fx| fx.deinit(app.allocator);
    app.preset_audition_original_fx = null;
    app.preset_audition_active = false;
    if (chosen.source != .hit) return close(app);
    const next = app.browser_purpose.load_pad + 1;
    if (after == .close or next == ws.dsp.DrumMachine.max_pads) return app.closeBrowser();

    // Keep the search, scroll and selection. Returning to files should
    // target the same pad as the picker and the grid cursor.
    _ = app.session.engine.send(.preview_stop);
    app.browser_purpose.load_pad = next;
    app.drum_cursor[0] = next;
}
