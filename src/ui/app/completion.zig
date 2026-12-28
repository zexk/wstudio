//! Command-line history recall and `:`-prompt tab completion - split out
//! of ui/app.zig. `TabCycle` (the completion-in-progress state) stays a
//! type on `App` itself, since it's also an `App` field
//! (`tab_cycle: ?TabCycle`); everything here re-exports under its
//! original name so self.pushCommandHistory(...)-style call sites
//! elsewhere in App keep compiling unchanged.

const std = @import("std");
const ws = @import("wstudio");
const modal_mod = ws.input;
const cmd_mod = @import("../cmd.zig");
const commands = @import("../commands.zig");
const commands_load = @import("../commands/load.zig");
const fuzzy = @import("../fuzzy.zig");
const cmd_history_store = @import("../store/command_history.zig");
const config_mod = @import("../../config.zig");

const app_mod = @import("../app.zig");
const App = app_mod.App;
const TabCycle = App.TabCycle;
const copyTruncated = app_mod.copyTruncated;
const cmds_cap = App.cmds_cap;

/// Record a submitted `:` command for later up/down recall. Skips blanks
/// and immediate repeats (shell-history convention); drops the oldest
/// entry once at capacity. Persists the updated list to disk (best-
/// effort - see `cmd_history_store.save`) so it survives across runs.
pub fn pushCommandHistory(self: *App, text: []const u8) void {
    if (!pushHistory(self.allocator, &self.cmd_history, self.cmd_history_cap, text, &self.cmd_history_pos)) return;
    cmd_history_store.save(self.allocator, self.io, self.cmd_history.items, self.search_history.items) catch {};
}

pub fn commandHistoryPrev(self: *App, match_stem: bool) void {
    recallPrev(&self.modal, self.cmd_history.items, &self.cmd_history_pos, &self.cmd_history_stem, &self.cmd_history_stem_len, match_stem);
}

pub fn commandHistoryNext(self: *App, match_stem: bool) void {
    recallNext(&self.modal, self.cmd_history.items, &self.cmd_history_pos, &self.cmd_history_stem, self.cmd_history_stem_len, match_stem);
}

pub fn pushSearchHistory(self: *App, text: []const u8) void {
    if (!pushHistory(self.allocator, &self.search_history, self.cmd_history_cap, text, &self.search_history_pos)) return;
    cmd_history_store.save(self.allocator, self.io, self.cmd_history.items, self.search_history.items) catch {};
}

pub fn searchHistoryPrev(self: *App, match_stem: bool) void {
    recallPrev(&self.modal, self.search_history.items, &self.search_history_pos, &self.search_history_stem, &self.search_history_stem_len, match_stem);
}

pub fn searchHistoryNext(self: *App, match_stem: bool) void {
    recallNext(&self.modal, self.search_history.items, &self.search_history_pos, &self.search_history_stem, self.search_history_stem_len, match_stem);
}

fn loadHistory(modal: *modal_mod.ModalInput, text: []const u8) void {
    const len = copyTruncated(&modal.cmd_buf, text);
    modal.cmd_len = len;
    modal.cmd_cursor = len;
}

fn pushHistory(allocator: std.mem.Allocator, history: *std.ArrayListUnmanaged([]const u8), cap: usize, text: []const u8, pos: *usize) bool {
    if (text.len == 0) return false;
    const owned = allocator.dupe(u8, text) catch return false;
    history.ensureUnusedCapacity(allocator, 1) catch {
        allocator.free(owned);
        return false;
    };
    for (history.items, 0..) |old, i| {
        if (std.mem.eql(u8, old, text)) {
            allocator.free(history.orderedRemove(i));
            break;
        }
    }
    if (history.items.len >= cap) allocator.free(history.orderedRemove(0));
    history.appendAssumeCapacity(owned);
    pos.* = history.items.len;
    return true;
}

fn recallPrev(modal: *modal_mod.ModalInput, history: []const []const u8, pos: *usize, stem_buf: *[modal_mod.ModalInput.max_cmd_len]u8, stem_len: *usize, match_stem: bool) void {
    if (history.len == 0 or pos.* == 0) return;
    if (pos.* == history.len) {
        stem_len.* = copyTruncated(stem_buf, modal.cmd_buf[0..modal.cmd_len]);
    }
    const stem = stem_buf[0..stem_len.*];
    var i = pos.*;
    while (i > 0) {
        i -= 1;
        if (!match_stem or std.mem.startsWith(u8, history[i], stem)) {
            pos.* = i;
            loadHistory(modal, history[i]);
            return;
        }
    }
}

fn recallNext(modal: *modal_mod.ModalInput, history: []const []const u8, pos: *usize, stem_buf: *const [modal_mod.ModalInput.max_cmd_len]u8, stem_len: usize, match_stem: bool) void {
    if (pos.* >= history.len) return;
    const stem = stem_buf[0..stem_len];
    var i = pos.* + 1;
    while (i < history.len) : (i += 1) {
        if (!match_stem or std.mem.startsWith(u8, history[i], stem)) {
            pos.* = i;
            loadHistory(modal, history[i]);
            return;
        }
    }
    pos.* = history.len;
    loadHistory(modal, stem);
}

/// Tab-completes the command name (before the first space), or - for a
/// commands with a known set of values - the argument after it. Requires the cursor to be at the end
/// of the buffer: completing a token with more already typed after it
/// has no obvious insertion point, so mid-line Tab is a no-op.
pub fn completeCommand(self: *App, direction: i32) void {
    const buf = self.modal.cmd_buf[0..self.modal.cmd_len];
    if (buf.len == 0 or self.modal.cmd_cursor != self.modal.cmd_len) return;

    if (std.mem.indexOfScalar(u8, buf, ' ')) |sp| {
        self.completeArgument(buf, sp, direction);
        return;
    }

    self.suggest_popup_open = true;
    // Offer the same in-scope, mnemonic names as the popup. Compatibility
    // aliases and force variants remain dispatchable when typed in full.
    const active = commands_load.activeScope(self);
    var name_buf: [cmds_cap][]const u8 = undefined;
    var n: usize = 0;
    for (self.allCmds()) |c| {
        if (cmd_mod.hiddenFromCompletion(c) or !cmd_mod.visible(c, active)) continue;
        name_buf[n] = c.name;
        n += 1;
    }
    self.cycleCompletion(0, buf, .command_name, name_buf[0..n], direction);
}

fn enumKeywords(comptime T: type) []const []const u8 {
    const names = comptime blk: {
        const tags = std.meta.tags(T);
        var values: [tags.len][]const u8 = undefined;
        for (tags, 0..) |tag, i| values[i] = @tagName(tag);
        break :blk values;
    };
    return &names;
}

const instrument_names: []const []const u8 = &.{ "audio", "synth", "sampler", "drum", "slicer", "soundfont", "acoustic" };

/// Complete the token at this argument position, leaving preceding fields
/// and their exact spacing alone.
fn keywordChoices(name: []const u8, prefix: []const u8) ?[]const []const u8 {
    var words = std.mem.tokenizeScalar(u8, prefix, ' ');
    const first = words.next();
    const second = words.next();
    const third = words.next();
    if (words.next() != null) return null;
    if (first == null) {
        for ([_][]const u8{ "metronome", "punch", "ghost", "audition" }) |toggle| {
            if (std.mem.eql(u8, name, toggle)) return &.{ "on", "off" };
        }
        if (std.mem.eql(u8, name, "monitor")) return &.{ "off", "auto", "on" };
        if (std.mem.eql(u8, name, "automation-mode")) return enumKeywords(ws.dsp.automation.RecordMode);
        if (std.mem.eql(u8, name, "tuning")) return enumKeywords(ws.dsp.tuning.Preset);
        if (std.mem.eql(u8, name, "arpeggiate")) return &.{ "up", "down" };
        if (std.mem.eql(u8, name, "resample")) return &.{ "off", "master" };
        if (std.mem.eql(u8, name, "track-instrument")) return instrument_names;
    } else if (second == null) {
        if (std.mem.eql(u8, name, "ctrl")) return enumKeywords(ws.dsp.lfo.Shape);
        if (std.mem.eql(u8, name, "track-group")) return &.{"none"};
        if (std.mem.eql(u8, name, "track-instrument")) {
            _ = std.fmt.parseInt(u16, first.?, 10) catch return null;
            return instrument_names;
        }
    } else if (third == null) {
        if (std.mem.eql(u8, name, "tempo-point")) return &.{ "step", "ramp" };
        if (std.mem.eql(u8, name, "clip-fade")) return enumKeywords(ws.arrangement.FadeCurve);
        if (std.mem.eql(u8, name, "track-send")) return &.{ "none", "master" };
    } else {
        if (std.mem.eql(u8, name, "automation-point")) return enumKeywords(ws.dsp.automation.Curve);
        if (std.mem.eql(u8, name, "track-send") and !std.ascii.eqlIgnoreCase(third.?, "none")) return &.{ "pre", "post" };
    }
    return null;
}

/// Tab-completes the argument after `buf[0..name_end]` against a small
/// fixed value set - drum-kit/synth-preset names, and short command
/// keywords such as metronome on/off or take next/prev. Preset and kit
/// names can contain spaces.
pub fn completeArgument(self: *App, buf: []const u8, name_end: usize, direction: i32) void {
    const name = buf[0..name_end];
    const arg = std.mem.trimStart(u8, buf[name_end + 1 ..], " ");
    const start = buf.len - arg.len;
    const token = if (std.mem.lastIndexOfScalar(u8, arg, ' ')) |sp| sp + 1 else 0;
    if (keywordChoices(name, arg[0..token])) |choices| {
        self.cycleCompletion(start + token, arg[token..], .keyword, choices, direction);
        return;
    }
    var name_buf: [cmds_cap][]const u8 = undefined;
    const active = commands_load.activeScope(self);
    if (std.mem.eql(u8, name, "drum-kit") or (std.mem.eql(u8, name, "preset") and active == .drum)) {
        var n: usize = 0;
        for (self.user_drum_kits.items) |kit| {
            if (n >= name_buf.len) break;
            name_buf[n] = kit.name;
            n += 1;
        }
        for (ws.dsp.drum_kit.variants) |v| {
            if (n >= name_buf.len) break;
            name_buf[n] = v.name;
            n += 1;
        }
        self.cycleCompletion(start, arg, .drum_kit, name_buf[0..n], direction);
    } else if (std.mem.eql(u8, name, "synth-preset") or (std.mem.eql(u8, name, "preset") and active == .synth)) {
        var n: usize = 0;
        for (self.user_synth_presets.items) |p| {
            if (n >= name_buf.len) break;
            name_buf[n] = p.name;
            n += 1;
        }
        for (ws.dsp.synth_presets.presets) |p| {
            if (n >= name_buf.len) break;
            name_buf[n] = p.name;
            n += 1;
        }
        self.cycleCompletion(start, arg, .synth_preset, name_buf[0..n], direction);
    } else if (std.mem.eql(u8, name, "library") or (std.mem.eql(u8, name, "preset") and active == .acoustic)) {
        const ids = std.meta.tags(ws.dsp.builtin_library.Id);
        for (ids, 0..) |id, i| name_buf[i] = @tagName(id);
        self.cycleCompletion(start, arg, .library, name_buf[0..ids.len], direction);
    } else if (std.mem.eql(u8, name, "euclid")) {
        var n: usize = 0;
        for (commands.euclid_presets) |preset| {
            name_buf[n] = preset.name;
            n += 1;
        }
        self.cycleCompletion(start, arg, .euclid, name_buf[0..n], direction);
    } else if (std.mem.eql(u8, name, "take")) {
        self.cycleCompletion(start, arg, .take, &.{ "next", "prev" }, direction);
    } else if (std.mem.eql(u8, name, "comp")) {
        self.cycleCompletion(start, arg, .comp_take, &.{ "1", "2", "3", "4", "5", "6", "7", "8" }, direction);
    } else if (std.mem.eql(u8, name, "scale") or std.mem.eql(u8, name, "snap-scale")) {
        // A root followed by a space narrows the next token to scale types.
        const first = arg;
        if (std.mem.indexOfScalar(u8, first, ' ')) |sp| {
            if (ws.theory.parsePitchClass(first[0..sp]) == null) return;
            const rest = std.mem.trimStart(u8, first[sp..], " ");
            const kinds = std.meta.tags(ws.theory.ScaleType);
            for (kinds, 0..) |kind, i| name_buf[i] = kind.label();
            self.cycleCompletion(buf.len - rest.len, rest, .scale, name_buf[0..kinds.len], direction);
            return;
        }
        // The first token can be off, a root pitch class, or a scale type.
        // `:snap-scale` parses its args through cmdScale, so it completes
        // the same way, minus "off" (there's nothing to snap to).
        var n: usize = 0;
        if (std.mem.eql(u8, name, "scale")) {
            name_buf[n] = "off";
            n += 1;
        }
        for (0..12) |pc| {
            name_buf[n] = ws.theory.pitchClassName(@intCast(pc));
            n += 1;
        }
        for (std.meta.tags(ws.theory.ScaleType)) |t| {
            name_buf[n] = t.label();
            n += 1;
        }
        self.cycleCompletion(buf.len - first.len, first, .scale, name_buf[0..n], direction);
    } else if (std.mem.eql(u8, name, "colorscheme") or std.mem.eql(u8, name, "colo")) {
        // TUI also offers "none" (turns the terminal-palette theme back
        // off); the GUI panel skin has no such state.
        const frontend: config_mod.Frontend = if (self.lua_runtime) |rt| rt.frontend else .tui;
        var n: usize = 0;
        if (frontend == .tui) {
            name_buf[n] = "none";
            n += 1;
        }
        for (std.meta.tags(ws.theme_identity.Name)) |t| {
            name_buf[n] = @tagName(t);
            n += 1;
        }
        self.cycleCompletion(start, arg, .colorscheme, name_buf[0..n], direction);
    }
}

/// Sort context for the fuzzy fallback below: ranks candidate indices by how
/// well the value they point at scores against the stem.
const Ranker = struct {
    stem: []const u8,
    values: []const []const u8,

    fn before(self: Ranker, a: usize, b: usize) bool {
        const sa = fuzzy.score(self.stem, self.values[a]) orelse std.math.minInt(i32);
        const sb = fuzzy.score(self.stem, self.values[b]) orelse std.math.minInt(i32);
        return sa > sb;
    }
};

/// Shared by `completeCommand`/`completeArgument`. `current_text` is
/// whatever `values`-completable text is in cmd_buf right now (may
/// already be a candidate from a previous cycle step, not necessarily
/// what the user typed). If it matches an in-progress cycle's
/// the last candidate exactly, we're continuing that cycle: keep filtering
/// on its original `stem` and advance to the next candidate. Otherwise
/// `current_text` itself is treated as a fresh stem (typing, deleting,
/// or switching commands all fail that check, so the next Tab starts
/// over - no separate reset wiring needed). A single match always
/// completes in full plus a trailing space, cycle or not.
pub fn cycleCompletion(self: *App, insert_at: usize, current_text: []const u8, source: TabCycle.Source, values: []const []const u8, direction: i32) void {
    var stem_buf: [modal_mod.ModalInput.max_cmd_len]u8 = undefined;
    var stem: []const u8 = undefined;
    var prev_index: ?usize = null;

    if (self.tab_cycle) |tc| {
        if (tc.insert_at == insert_at and tc.source == source and std.mem.eql(u8, tc.candidate(), current_text)) {
            prev_index = tc.index;
            @memcpy(stem_buf[0..tc.stem_len], tc.stem());
            stem = stem_buf[0..tc.stem_len];
        }
    }
    if (prev_index == null) {
        // Fresh stem - snapshot `current_text` before cmd_buf gets
        // overwritten below (it may alias cmd_buf directly).
        const len = copyTruncated(&stem_buf, current_text);
        stem = stem_buf[0..len];
    }

    var match_idx: [cmds_cap]usize = undefined;
    var match_count: usize = 0;
    var has_prefix = false;
    if (source == .command_name) for (values) |v| {
        if (std.mem.startsWith(u8, v, stem)) {
            has_prefix = true;
            break;
        }
    };
    for (values, 0..) |v, i| {
        if (source == .command_name) {
            if (has_prefix) {
                if (!std.mem.startsWith(u8, v, stem)) continue;
            } else if (!fuzzy.matches(stem, v)) continue;
        } else if (!std.mem.startsWith(u8, v, stem)) continue;
        if (match_count < match_idx.len) match_idx[match_count] = i;
        match_count += 1;
    }
    if (match_count == 0) return;

    // The prefix path is already ordered by the command table; the fuzzy
    // fallback is not, so tab would otherwise walk table order and hand back
    // the loosest match first. Deterministic for a given stem, so cycling
    // with repeated tabs still visits each candidate once.
    if (source == .command_name and !has_prefix) {
        std.sort.insertion(usize, match_idx[0..@min(match_count, match_idx.len)], Ranker{ .stem = stem, .values = values }, Ranker.before);
    }

    if (match_count == 1) {
        self.tab_cycle = null;
        const candidate = values[match_idx[0]];
        const new_end = insert_at + candidate.len;
        if (new_end > self.modal.cmd_buf.len) return;
        @memcpy(self.modal.cmd_buf[insert_at..new_end], candidate);
        self.modal.cmd_len = new_end;
        self.modal.cmd_cursor = new_end;
        if (self.modal.cmd_len < self.modal.cmd_buf.len) {
            self.modal.cmd_buf[self.modal.cmd_len] = ' ';
            self.modal.cmd_len += 1;
            self.modal.cmd_cursor += 1;
        }
        return;
    }

    const index: usize = if (prev_index) |pi| blk: {
        const next = @as(i64, @intCast(pi)) + direction;
        if (next < 0 or next >= match_count) {
            const new_end = insert_at + stem.len;
            @memcpy(self.modal.cmd_buf[insert_at..new_end], stem);
            self.modal.cmd_len = new_end;
            self.modal.cmd_cursor = new_end;
            self.tab_cycle = null;
            return;
        }
        break :blk @intCast(next);
    } else if (direction < 0)
        match_count - 1
    else
        0;
    const candidate = values[match_idx[index]];
    const new_end = insert_at + candidate.len;
    if (new_end > self.modal.cmd_buf.len) return;
    @memcpy(self.modal.cmd_buf[insert_at..new_end], candidate);
    self.modal.cmd_len = new_end;
    self.modal.cmd_cursor = new_end;

    var tc: TabCycle = .{ .insert_at = insert_at, .stem_len = stem.len, .source = source, .index = index, .candidate_len = candidate.len };
    @memcpy(tc.candidate_buf[0..candidate.len], candidate);
    @memcpy(tc.stem_buf[0..stem.len], stem);
    self.tab_cycle = tc;
}

/// The in-progress command-name Tab-cycle, but only if `cmd_buf` still
/// holds exactly what that cycle last wrote there (same check
/// `cycleCompletion` uses to decide whether to continue a cycle vs.
/// start fresh) - shared by `suggestionSelected`/`suggestionFilterText`.
/// Returns a pointer into `self.tab_cycle` (not a copy) since
/// `suggestionFilterText` hands back a slice borrowed from `stem_buf`
/// that needs to outlive this call.
pub fn activeCommandCycle(self: *const App) ?*const TabCycle {
    if (self.tab_cycle) |*tc| {
        if (tc.insert_at == 0 and tc.source == .command_name and self.completionActive()) {
            return tc;
        }
    }
    return null;
}

/// Whether cmd_buf still contains the candidate written by the active Tab
/// cycle. Ctrl-P/Ctrl-N use this to cycle completion only until typing or
/// cursor movement invalidates it, then return to history traversal.
pub fn completionActive(self: *const App) bool {
    const tc = self.tab_cycle orelse return false;
    return self.modal.cmd_cursor == self.modal.cmd_len and
        tc.insert_at <= self.modal.cmd_len and
        std.mem.eql(u8, tc.candidate(), self.modal.cmd_buf[tc.insert_at..self.modal.cmd_len]);
}

/// Ctrl-E during completion restores the exact token typed before Tab.
/// Outside an active cycle App leaves Ctrl-E to normal end-of-line motion.
pub fn cancelCompletion(self: *App) bool {
    if (!self.completionActive()) return false;
    const tc = &self.tab_cycle.?;
    const new_end = tc.insert_at + tc.stem_len;
    @memcpy(self.modal.cmd_buf[tc.insert_at..new_end], tc.stem());
    self.modal.cmd_len = new_end;
    self.modal.cmd_cursor = new_end;
    self.tab_cycle = null;
    self.suggest_popup_open = false;
    return true;
}

/// Ctrl-Y keeps the selected candidate but leaves completion mode.
pub fn acceptCompletion(self: *App) bool {
    if (!self.completionActive()) return false;
    self.tab_cycle = null;
    self.suggest_popup_open = false;
    return true;
}

/// Which match `draw`'s command-name suggestion popup should highlight:
/// otherwise 0 - the top match, matching Neovim's wildmenu highlighting
/// the first candidate before Tab has ever been pressed.
///
/// Re-derive the position from the popup's filtered enumeration rather
/// than coupling rendering to the completion cycle's internal index.
pub fn suggestionSelected(self: *const App, active: cmd_mod.Scope) usize {
    const tc = self.activeCommandCycle() orelse return 0;
    var idx: usize = 0;
    for (self.allCmds()) |c| {
        if (cmd_mod.hiddenFromCompletion(c) or !cmd_mod.visible(c, active)) continue;
        if (!cmd_mod.suggestionMatch(self.allCmds(), c, tc.stem(), active)) continue;
        if (std.mem.eql(u8, c.name, tc.candidate())) return idx;
        idx += 1;
    }
    // The completed candidate is itself hidden from the popup (an
    // alias or bang variant) - nothing in the visible list corresponds
    // to it, so fall back to the top row rather than an index that
    // would highlight an unrelated candidate.
    return 0;
}

/// Text `draw`'s suggestion popup filters candidates against. Tab
/// completion overwrites `cmd_buf` with the candidate name itself (so
/// the buffer is always a valid, submittable command) - filtering the
/// popup on that literal text would collapse it to a single match the
/// instant Tab landed on any candidate, hiding the very list Tab was
/// supposed to reveal. While a cycle is active, filter on its
/// `stem` (what was actually typed) instead; only fall back to the
/// live buffer when there's no cycle to track (plain typing).
pub fn suggestionFilterText(self: *const App) []const u8 {
    if (self.activeCommandCycle()) |tc| return tc.stem();
    return self.modal.cmd_buf[0..self.modal.cmd_len];
}
