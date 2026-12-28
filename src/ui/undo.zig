//! Undo/redo history for content edits (UI thread only).
//! See docs/undo-redo.md for the snapshot, swap, and scope design.

const std = @import("std");
const ws = @import("wstudio");

const Note = ws.dsp.pattern.Note;
const MidiEvent = ws.dsp.pattern.MidiEvent;
const TempoPoint = ws.time_map.TempoPoint;
const DrumMachine = ws.dsp.DrumMachine;
const Slicer = ws.dsp.Slicer;
const Pad = ws.dsp.Pad;
const Clip = ws.Clip;
const Fx = ws.Fx;
const Rack = ws.Rack;
const Section = ws.Section;

/// Default entries kept on the undo side; the oldest fall off beyond this.
/// Overridable per-session via `History.cap` (see `wstudio.o.undo_history_entries`).
pub const max_entries: usize = 64;

pub const ClipLocation = struct { tick: u32, layer: u8 };

/// The editor link can change before undo. The edit still belongs to the
/// original clip. Initially its notes match the live pattern. On a swap
/// we keep the displaced clip separately from the current piano roll.
pub const MelodicState = struct {
    track: u16,
    length_beats: f64,
    notes: []Note, // owned
    link: ?ClipLocation = null,
    /// Only an inline :snap-scale changes the key together with the notes.
    scale: ?struct { value: ?ws.theory.Scale } = null,
    clip: ?struct { location: ClipLocation, displaced: ?Clip.Melodic = null } = null,
    /// Starting a new phrase also stamps a clip and can evict neighbours.
    lane_clips: ?[]Clip = null,

    pub fn deinit(self: *MelodicState, allocator: std.mem.Allocator) void {
        allocator.free(self.notes);
        if (self.clip) |clip| if (clip.displaced) |m| allocator.free(m.notes);
        if (self.lane_clips) |clips| {
            var lane = LaneState{ .track = self.track, .clips = clips };
            lane.deinit(allocator);
        }
    }
};

/// Full state replaced by `:import-midi`. Ordinary piano-roll edits use the
/// smaller MelodicState; only import also owns retained channel events and the
/// project tempo map.
pub const MidiImportState = struct {
    melodic: MelodicState,
    midi_events: []MidiEvent,
    tempo_bpm: f64,
    tempo_points: []TempoPoint,

    pub fn deinit(self: *MidiImportState, allocator: std.mem.Allocator) void {
        self.melodic.deinit(allocator);
        allocator.free(self.midi_events);
        allocator.free(self.tempo_points);
    }
};

/// The live grid and an arrangement stamp have separate lifetimes. Opening
/// another editor can clear the link without changing which stamp was edited.
pub const StampState = struct {
    link: ?ClipLocation = null,
    clip: ?struct { location: ClipLocation, content: Clip.Drum } = null,

    pub fn deinit(self: *StampState, allocator: std.mem.Allocator) void {
        if (self.clip) |*c| DrumMachine.freeMidi(allocator, &c.content.midi);
        self.clip = null;
    }
};

/// One drum machine's whole pattern bank, active slot read from the live
/// state. Each captured slot's `midi` is a heap-owned deep copy (see
/// `history.captureDrum`) - `deinit` frees `variants[0..variant_count]`
/// (slots past that were never captured, see `DrumMachine.removeVariant`'s
/// doc comment on why the rest of the array can hold stale aliases).
/// Swing is a param, not captured.
pub const DrumState = struct {
    track: u16,
    stamp: StampState = .{},
    variants: [DrumMachine.max_variants]DrumMachine.Variant,
    variant_count: u8,
    variant: u8,
    /// Per-pad loop length (`DrumMachine.pad_len`): content, not a mixer
    /// param - it changes which steps fire, and m/M pushes an entry, so it
    /// has to be in the snapshot for that entry to restore anything.
    pad_len: [DrumMachine.max_pads]u16,

    pub fn deinit(self: *DrumState, allocator: std.mem.Allocator) void {
        self.stamp.deinit(allocator);
        for (self.variants[0..self.variant_count]) |*v| DrumMachine.freeMidi(allocator, &v.midi);
    }
};

/// One slicer's whole state: the chop layout (slice regions + per-slice
/// params) and the whole pattern-variant bank (active slot read from the
/// live state, same as DrumState), so structural chops (:chop/:slice/
/// split/merge) and grid edits undo through the same entry. Each captured
/// Pad's `samples` field aliases whatever clip was loaded at capture time
/// and is NOT restored - applying re-points every slice at the slicer's
/// CURRENT buffer (same rule persist.zig's `reset_slices = false` load path
/// documents), so an entry captured before a slicer-view `:load` still
/// applies safely after it. Only changes to the chop layout move or reset
/// choke groups. A grid edit leaves later mixer changes alone.
///
/// Each captured slot's `midi` is a heap-owned deep copy, exactly like
/// `DrumState`'s since the slicer moved to the same note storage; `deinit`
/// frees `variants[0..variant_count]` for the same reason.
pub const SlicerState = struct {
    track: u16,
    stamp: StampState = .{},
    slice_count: u8,
    slices: [Slicer.max_slices]Pad,
    choke_group: ?[Slicer.max_slices]u8 = null,
    variants: [Slicer.max_variants]Slicer.Variant,
    variant_count: u8,
    variant: u8,
    /// Per-slice loop length, captured for the same reason
    /// `DrumState.pad_len` is.
    slice_len: [Slicer.max_slices]u16,

    pub fn deinit(self: *SlicerState, allocator: std.mem.Allocator) void {
        self.stamp.deinit(allocator);
        for (self.variants[0..self.variant_count]) |*v| Slicer.freeMidi(allocator, &v.midi);
    }
};

/// One arrangement lane's clips (deep copies; melodic notes owned).
pub const LaneState = struct {
    track: u16,
    clips: []Clip, // owned, including each melodic clip's notes

    pub fn deinit(self: *LaneState, allocator: std.mem.Allocator) void {
        for (self.clips) |*c| c.deinit(allocator);
        allocator.free(self.clips);
    }
};

/// Several lanes snapshotted together, so one arrangement-wide edit - a
/// linewise (`V`) visual range spanning every lane - undoes in a single
/// step instead of one `u` per lane.
pub const MultiLaneState = struct {
    /// A list rather than a plain slice because `retargetStack` drops the
    /// lanes a deleted track took with it - shrinking an owned slice and
    /// then freeing the shortened one is an invalid free.
    lanes: std.ArrayListUnmanaged(LaneState), // owned, as is each lane's clips
    sections: []Section = &.{},

    pub fn deinit(self: *MultiLaneState, allocator: std.mem.Allocator) void {
        for (self.lanes.items) |*l| l.deinit(allocator);
        self.lanes.deinit(allocator);
        for (self.sections) |section| allocator.free(section.name);
        allocator.free(self.sections);
    }
};

/// Which FX chain an `.fx` entry targets - track/master/group index baked
/// in at capture time, so undo/redo apply to the right chain even if the
/// user has since navigated away from the FX view that made the edit.
pub const FxTarget = union(enum) {
    track: u16,
    master,
    group: u8,

    pub fn eql(a: FxTarget, b: FxTarget) bool {
        return switch (a) {
            // zig fmt: off
            .track => |ta| switch (b) { .track => |tb| ta == tb, else => false },
            .master => b == .master,
            .group => |ga| switch (b) { .group => |gb| ga == gb, else => false },
            // zig fmt: on
        };
    }
};

/// One FX chain's whole ordered unit list (deep copy, via `Fx.dupe` - same
/// payload-clone rule `Rack.dupe` uses for track duplication). Covers both
/// param nudges and structural edits (insert/remove/reorder/bypass) alike,
/// since either reshapes the same chain.
pub const FxState = struct {
    target: FxTarget,
    fx: Fx, // owned deep copy

    pub fn deinit(self: *FxState, allocator: std.mem.Allocator) void {
        self.fx.deinit(allocator);
    }
};

/// A coalesced run of h/l/H/L nudges on one synth/sampler param. `value`
/// is the ABSOLUTE param value `applyEntry` should restore (captured on
/// the control thread when the batch opened - see `PolySynth.paramValue`
/// and friends), sent through `Engine.setTrackParam`; applying it
/// hands back the value it displaced as the entry parked on the opposite
/// stack, which works symmetrically for undo and redo. Absolute, not a
/// replayed delta: a delta lands wrong whenever any nudge in the batch
/// hit the param's clamp, and enum/toggle params treat any nonzero delta
/// as a single step, so a coalesced sum couldn't round-trip them.
pub const ParamNudgeState = struct {
    track: u16,
    id: u16,
    value: f32,
    /// Changing a pad's playback duration can shorten its envelope and fades.
    times: ?[time_ids.len]f32 = null,
    sync: ?struct { pitch: f32, warp: f32 } = null,
    lfo: ?ws.dsp.synth.LfoWaveShape = null,
    pub const time_ids = [_]u16{ 3, 4, 6, 10, 11 };
};

/// :spread changes pitch and can shorten the same times as a pitch nudge.
pub const DrumSpreadState = struct {
    track: u16,
    pads: [DrumMachine.max_pads]?[ids.len]f32 = @splat(null),
    pub const ids = [_]u16{ws.dsp.pad.pitch_id} ++ ParamNudgeState.time_ids;
};

pub const ModTargetState = struct {
    track: u16,
    row: u8,
    target: ws.Rack.ModTarget,
};

pub const SwingState = struct {
    track: u16,
    value: f32,
};

pub const MixerField = enum { gain, pan };

pub const MixerTarget = union(enum) { track: u16, group: u8 };

pub const MixerState = struct {
    target: MixerTarget,
    field: MixerField,
    value: f32,
};

/// The same snapshot stays pending while nudges coalesce.
pub const PendingParamNudge = ParamNudgeState;

/// An FX param-nudge batch still open (cursor hasn't moved off this unit's
/// param row yet). `before` is the chain snapshot captured when the batch
/// started; flushing pushes it and clears this.
pub const PendingFxNudge = struct {
    target: FxTarget,
    focus: usize,
    param: usize,
    before: FxState, // owned deep copy

    pub fn deinit(self: *PendingFxNudge, allocator: std.mem.Allocator) void {
        self.before.deinit(allocator);
    }
};

/// References removed from other parts of the project when a track goes.
pub const TrackReferences = struct {
    const controller = ws.dsp.controller;
    sidechains: std.ArrayList(struct { target: FxTarget, unit: u32, pad: ?u8 }) = .empty,
    targets: std.ArrayList(struct { controller: usize, index: usize, target: controller.Target }) = .empty,
    bindings: std.ArrayList(struct { index: usize, binding: controller.CcBinding }) = .empty,
    sends: std.ArrayList(struct { index: usize, lane: ws.dsp.automation.MixLane }) = .empty,

    pub fn deinit(self: *TrackReferences, allocator: std.mem.Allocator) void {
        self.sidechains.deinit(allocator);
        self.targets.deinit(allocator);
        self.bindings.deinit(allocator);
        for (self.sends.items) |send| allocator.free(send.lane.points);
        self.sends.deinit(allocator);
    }
};

/// A whole deleted track's full state (instrument, FX chain, sample audio,
/// arrangement clips, mixer metadata) - the undo-side counterpart to
/// `Session.deleteTrack`, reinserted at `track` via `Session.restoreTrack`.
/// `rack`/`clips` are deep copies (`Rack.dupe`/`Clip.dupe`, same precedent
/// `duplicateTrack` and the `.lane`/`.fx` entries above already use) taken
/// BEFORE the delete, so this entry owns memory the live session never
/// touches - no aliasing with `Session.retired_racks`, which the audio
/// thread may still be draining.
pub const TrackFullState = struct {
    track: u16,
    name: []u8, // owned
    gain_db: f32,
    pan: f32,
    muted: bool,
    soloed: bool,
    color: u8,
    group: ?u8,
    sends: [ws.max_sends_per_track]?ws.SendSlot,
    rack: *Rack, // owned deep copy
    clips: []Clip, // owned, including each melodic clip's notes

    refs: TrackReferences = .{},

    pub fn deinit(self: *TrackFullState, allocator: std.mem.Allocator) void {
        self.refs.deinit(allocator);
        allocator.free(self.name);
        self.rack.deinit(allocator);
        allocator.destroy(self.rack);
        for (self.clips) |*c| c.deinit(allocator);
        allocator.free(self.clips);
    }
};

/// The first sampler represents the original drum track in older history.
/// Other pads can move independently, even across an unrelated track.
pub const DrumSplit = struct {
    original: ?TrackFullState,
    count: u8,
    rows: [DrumMachine.max_pads]u16 = undefined,

    pub fn sortedRows(self: *const DrumSplit, buf: *[DrumMachine.max_pads]u16) []u16 {
        const sorted = buf[0..self.count];
        @memcpy(sorted, self.rows[0..self.count]);
        std.mem.sort(u16, sorted, {}, std.sort.asc(u16));
        return sorted;
    }

    pub fn collapsed(self: *const DrumSplit, track: u16) ?u16 {
        var index = track;
        for (self.rows[1..self.count]) |row| {
            if (row == track) return null;
            if (row < track) index -= 1;
        }
        return index;
    }

    fn expanded(self: *const DrumSplit, track: u16) u16 {
        var index = track;
        var buf: [DrumMachine.max_pads]u16 = undefined;
        for (self.sortedRows(&buf)) |row| {
            if (row != self.rows[0] and row <= index) index += 1;
        }
        return index;
    }

    fn swapRows(self: *DrumSplit, op: TrackRemap) ?TrackRemap {
        if (self.original) |*s| {
            const a = self.collapsed(op.swap.a);
            const b = self.collapsed(op.swap.b);
            for (self.rows[0..self.count]) |*row| row.* = op.apply(row.*).?;
            const earlier = TrackRemap{ .swap = .{ .a = a orelse return null, .b = b orelse return null } };
            s.track = earlier.apply(s.track).?;
            earlier.applyFx(&s.rack.fx);
            for (s.refs.sidechains.items) |*ref| {
                if (ref.target == .track) ref.target.track = earlier.apply(ref.target.track).?;
            }
            for (s.refs.targets.items) |*ref| ref.target.track = s.track;
            for (s.refs.bindings.items) |*ref| ref.binding.target.track = s.track;
            for (s.refs.sends.items) |*ref| ref.lane.target.send_level.track = s.track;
            return earlier;
        }
        const later = TrackRemap{ .swap = .{ .a = self.expanded(op.swap.a), .b = self.expanded(op.swap.b) } };
        self.rows[0] = later.apply(self.rows[0]).?;
        return later;
    }
};

/// A live track's rack + arrangement clips before a `Session.changeInstrumentKind`
/// swap (`:track-instrument`, the `I` keybind) - undo/redo's counterpart, applied
/// via `Session.restoreRackAt`. Unlike `TrackFullState` this carries no mixer
/// metadata (a kind swap never touches gain/pan/mute/solo/color/group) and never
/// shifts another track's index, so one variant covers both directions: applying
/// it always re-captures the track's CURRENT rack/clips first (to park on the
/// opposite stack) before swapping the stored ones in - see `history.applyEntry`'s
/// `.track_kind_swap` case.
pub const TrackKindSwapState = struct {
    track: u16,
    rack: *Rack, // owned deep copy
    clips: []Clip, // owned deep copy, including per-clip note data

    pub fn deinit(self: *TrackKindSwapState, allocator: std.mem.Allocator) void {
        self.rack.deinit(allocator);
        allocator.destroy(self.rack);
        for (self.clips) |*c| c.deinit(allocator);
        allocator.free(self.clips);
    }
};

/// How a structural track change (delete/swap/insert) reshapes a track index
/// baked into an undo entry. Applied by `History.retarget` to every entry
/// on both stacks right after the change, so old entries keep pointing at
/// the same physical track instead of the wrong one once indices shift.
/// `Session` uses the same union to keep sidechain routing in sync (see
/// `Session.remapSidechainSources`) - defined there, re-exported here.
pub const TrackRemap = ws.Session.TrackRemap;

pub const Entry = union(enum) {
    melodic: MelodicState,
    midi_import: MidiImportState,
    drum: DrumState,
    drum_spread: DrumSpreadState,
    slicer: SlicerState,
    lane: LaneState,
    lanes: MultiLaneState,
    /// The arrangement's named sections alone (owned, as is each name).
    /// `.lanes` already carries them, but a section edit touches no clip, so
    /// snapshotting every lane to undo one marker would be wasteful.
    sections: []Section,
    scale: ?ws.theory.Scale,
    tuning: ws.dsp.tuning.Tuning,
    loop: struct { enabled: bool, start: u32, end: u32, start_pending: bool },
    tempo: struct { bpm: f64, points: std.ArrayList(TempoPoint) },
    meter: struct { numerator: u8, denominator: u8, points: std.ArrayList(ws.time_map.MeterPoint) },
    fx: FxState,
    param_nudge: ParamNudgeState,
    sample_bank: struct { track: u16, bank: ws.dsp.SoundfontPlayer.Bank },
    wavetable: struct {
        track: u16,
        slot: ws.dsp.PolySynth.OscSlot,
        table: ws.dsp.wavetable.Wavetable,
        bundled: ?ws.dsp.synth.BundledWavetable,
    },
    mod_target: ModTargetState,
    swing: SwingState,
    mixer: MixerState,
    routing: struct { track: u16, group: ?u8, sends: [ws.max_sends_per_track]?ws.SendSlot },
    modulation: struct {
        controllers: @FieldType(ws.Project, "controllers"),
        bindings: @FieldType(ws.Project, "cc_bindings"),
    },
    rename: struct { target: MixerTarget, name: []u8 },
    clip_name: struct { track: u16, pad: ?u8, name: [Pad.name_len]u8 },
    macro_name: struct { track: u16, slot: u8, label: ws.dsp.synth.MacroLabel },
    /// A deleted track's full backup; applying re-inserts it (undo of a
    /// delete, or redo of a restore).
    track_insert: TrackFullState,
    drum_split: DrumSplit,
    /// Just the index of a live track; applying captures it fresh and
    /// deletes it (redo of a delete, or undo of a restore) - lightweight
    /// since `Session.deleteTrack` needs no prior snapshot to run.
    track_delete: u16,
    /// A live track's rack/clips before an instrument-kind swap; applying
    /// swaps the stored state back in via `Session.restoreRackAt` (undo or
    /// redo of `:track-instrument`/`I` - see `TrackKindSwapState`).
    track_kind_swap: TrackKindSwapState,

    pub fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .melodic => |*m| m.deinit(allocator),
            .midi_import => |*m| m.deinit(allocator),
            .drum => |*d| d.deinit(allocator),
            .slicer => |*s| s.deinit(allocator),
            .lane => |*l| l.deinit(allocator),
            .lanes => |*l| l.deinit(allocator),
            .sections => |s| {
                for (s) |section| allocator.free(section.name);
                allocator.free(s);
            },
            .fx => |*f| f.deinit(allocator),
            .scale, .tuning, .loop, .param_nudge, .drum_spread => {},
            inline .tempo, .meter => |*map| map.points.deinit(allocator),
            .sample_bank => |*s| s.bank.deinit(allocator),
            .wavetable => |*w| ws.dsp.wavetable.deinit(&w.table, allocator),
            .mod_target => {},
            .swing => {},
            .mixer, .routing, .modulation, .clip_name, .macro_name => {},
            .rename => |r| allocator.free(r.name),
            .track_insert => |*t| t.deinit(allocator),
            .drum_split => |*d| if (d.original) |*s| s.deinit(allocator),
            .track_delete => {},
            .track_kind_swap => |*t| t.deinit(allocator),
        }
    }

    pub fn label(self: *const Entry) []const u8 {
        return switch (self.*) {
            .melodic => "pattern",
            .midi_import => "MIDI import",
            .drum, .drum_spread => "drum",
            .slicer => "slicer",
            .lane, .lanes => "clip",
            .sections => "section",
            .scale => "scale",
            .tuning => "tuning",
            .loop => "loop",
            .tempo => "tempo",
            .meter => "meter",
            .fx => "fx",
            .routing => "routing",
            .modulation => "modulation",
            .rename, .clip_name, .macro_name => "rename",
            .param_nudge => "param",
            .sample_bank => "sample bank",
            .wavetable => "wavetable",
            .mod_target => "mod target",
            .swing => "swing",
            .mixer => "mixer",
            .track_insert, .track_delete => "track",
            .drum_split => "split drums",
            .track_kind_swap => "instrument",
        };
    }
};

pub const History = struct {
    undo_stack: std.ArrayListUnmanaged(Entry) = .empty,
    redo_stack: std.ArrayListUnmanaged(Entry) = .empty,
    cap: usize = max_entries,

    pub fn deinit(self: *History, allocator: std.mem.Allocator) void {
        deinitStackEntries(&self.undo_stack, allocator);
        deinitStackEntries(&self.redo_stack, allocator);
        self.undo_stack.deinit(allocator);
        self.redo_stack.deinit(allocator);
    }

    /// Drop both stacks: entries snapshot content of a specific session, so
    /// they must not survive a session swap (`:e`/`:new`) into another one.
    pub fn clear(self: *History, allocator: std.mem.Allocator) void {
        clearStack(&self.undo_stack, allocator);
        clearStack(&self.redo_stack, allocator);
    }

    /// Record a pre-edit state. A fresh edit invalidates the redo branch.
    /// Takes ownership of `entry` (freed on overflow or append failure).
    pub fn push(self: *History, allocator: std.mem.Allocator, entry: Entry) void {
        clearStack(&self.redo_stack, allocator);
        if (self.undo_stack.items.len >= self.cap) {
            var oldest = self.undo_stack.orderedRemove(0);
            oldest.deinit(allocator);
        }
        appendOwned(&self.undo_stack, allocator, entry);
    }

    pub fn popUndo(self: *History) ?Entry {
        return self.undo_stack.pop();
    }

    pub fn popRedo(self: *History) ?Entry {
        return self.redo_stack.pop();
    }

    /// Park the state an undo displaced, so redo can bring it back.
    pub fn parkRedo(self: *History, allocator: std.mem.Allocator, entry: Entry) void {
        appendOwned(&self.redo_stack, allocator, entry);
    }

    /// Park the state a redo displaced, back onto the undo side. Unlike
    /// `push`, this must not clear the redo branch being walked.
    pub fn parkUndo(self: *History, allocator: std.mem.Allocator, entry: Entry) void {
        appendOwned(&self.undo_stack, allocator, entry);
    }

    /// Remap every undo/redo entry's track index after a structural track
    /// change (see `TrackRemap`), dropping any entry whose track no longer
    /// exists. Returns how many entries were dropped, for a user-facing
    /// status message. Iterates back-to-front so mid-list removals don't
    /// disturb not-yet-visited indices.
    pub fn retarget(self: *History, allocator: std.mem.Allocator, remap: TrackRemap) usize {
        return retargetStack(&self.undo_stack, allocator, remap, .undo) +
            retargetStack(&self.redo_stack, allocator, remap, .redo);
    }

    /// Redo targets already name tracks as they will be when replayed.
    /// Moving them with the live layout would discard edits to a track
    /// temporarily removed by undoing its creation.
    pub fn retargetOlder(self: *History, allocator: std.mem.Allocator, remap: TrackRemap) void {
        _ = retargetStack(&self.undo_stack, allocator, remap, .undo);
    }

    /// Drop every `.fx` entry targeting group `idx` on both stacks. Unlike
    /// `retarget`, a deleted group is never remapped to a new index - its
    /// slot is reused as-is by the next `addGroup`, so any entry still
    /// naming it must be dropped rather than shifted. Returns how many
    /// entries were dropped, for a user-facing status message.
    pub fn dropGroup(self: *History, allocator: std.mem.Allocator, idx: u8) usize {
        return dropGroupStack(&self.undo_stack, allocator, idx) +
            dropGroupStack(&self.redo_stack, allocator, idx);
    }
};

fn deinitStackEntries(stack: *std.ArrayListUnmanaged(Entry), allocator: std.mem.Allocator) void {
    for (stack.items) |*entry| entry.deinit(allocator);
}

fn clearStack(stack: *std.ArrayListUnmanaged(Entry), allocator: std.mem.Allocator) void {
    deinitStackEntries(stack, allocator);
    stack.clearRetainingCapacity();
}

fn appendOwned(stack: *std.ArrayListUnmanaged(Entry), allocator: std.mem.Allocator, entry: Entry) void {
    stack.append(allocator, entry) catch {
        var owned = entry;
        owned.deinit(allocator);
    };
}

fn dropGroupStack(stack: *std.ArrayListUnmanaged(Entry), allocator: std.mem.Allocator, idx: u8) usize {
    var dropped: usize = 0;
    var i: usize = stack.items.len;
    while (i > 0) {
        i -= 1;
        const drop = switch (stack.items[i]) {
            .fx => |*f| blk: {
                f.fx.clearGroupSidechains(idx);
                break :blk f.target == .group and f.target.group == idx;
            },
            inline .track_insert, .routing, .drum_split => |*state, tag| blk: {
                const s = if (tag == .drum_split) &(state.original orelse break :blk false) else state;
                if (s.group == idx) s.group = null;
                for (&s.sends) |*slot| {
                    const send = slot.* orelse continue;
                    if (send.target == .group and send.target.group == idx) slot.* = null;
                }
                if (tag == .routing) break :blk false;
                s.rack.fx.clearGroupSidechains(idx);
                var j = s.refs.sidechains.items.len;
                while (j > 0) {
                    j -= 1;
                    const dest = s.refs.sidechains.items[j].target;
                    if (dest == .group and dest.group == idx) _ = s.refs.sidechains.swapRemove(j);
                }
                break :blk false;
            },
            .track_kind_swap => |s| blk: {
                s.rack.fx.clearGroupSidechains(idx);
                break :blk false;
            },
            inline .mixer, .rename => |m| switch (m.target) {
                .group => |g| g == idx,
                else => false,
            },
            else => false,
        };
        if (drop) {
            var removed = stack.orderedRemove(i);
            removed.deinit(allocator);
            dropped += 1;
        }
    }
    return dropped;
}

/// Embedded references name tracks as they will be when the snapshot is
/// applied. Inserts and deletes unwind first, but a J/K swap persists.
fn swapSavedReferences(entry: *Entry, current: TrackRemap, direct: TrackRemap) ?TrackRemap {
    var op = current;
    switch (entry.*) {
        .modulation => |*m| {
            for (&m.controllers) |*slot| {
                if (slot.*) |*c| c.remapTracks(op, TrackRemap.apply);
            }
            for (&m.bindings) |*slot| {
                if (slot.*) |*b| b.target.track = op.apply(b.target.track).?;
            }
        },
        .drum_split => |*split| return split.swapRows(op),
        .fx => |*f| op.applyFx(&f.fx),
        .track_kind_swap => |s| op.applyFx(&s.rack.fx),
        .track_insert => |*s| {
            // The backup and the entries replayed next include this gap.
            const insert = TrackRemap{ .insert = s.track };
            op.swap.a = insert.apply(op.swap.a).?;
            op.swap.b = insert.apply(op.swap.b).?;
            op.applyFx(&s.rack.fx);
            for (s.refs.sidechains.items) |*ref| {
                if (ref.target == .track) ref.target.track = op.apply(ref.target.track).?;
            }
        },
        .track_delete => |idx| {
            // The two tracks are neighbours. Removing either cancels
            // the swap for subsequent snapshots. A preceding track shifts both.
            if (idx == direct.swap.a or idx == direct.swap.b) return null;
            if (idx < direct.swap.a) op.swap.a -|= 1;
            if (idx < direct.swap.b) op.swap.b -|= 1;
        },
        else => {},
    }
    return op;
}

fn retargetStack(stack: *std.ArrayListUnmanaged(Entry), allocator: std.mem.Allocator, live: TrackRemap, comptime side: enum { undo, redo }) usize {
    var swap: ?TrackRemap = if (live == .swap) live else null;
    var dropped: usize = 0;
    var i: usize = stack.items.len;
    while (i > 0) {
        i -= 1;
        // Undo targets follow live rows. Redo targets, like the references
        // inside snapshots, use the layout at the time of each edit.
        const remap = if (side == .redo and live == .swap) swap orelse break else live;
        if (swap) |op| swap = swapSavedReferences(&stack.items[i], op, remap);
        var keep = true;
        switch (stack.items[i]) {
            // zig fmt: off
            .melodic => |*m| if (remap.apply(m.track)) |nt| { m.track = nt; } else { keep = false; },
            .midi_import => |*m| if (remap.apply(m.melodic.track)) |nt| { m.melodic.track = nt; } else { keep = false; },
            .drum_spread => |*d| if (remap.apply(d.track)) |nt| { d.track = nt; } else { keep = false; },
            .drum => |*d| if (remap.apply(d.track)) |nt| { d.track = nt; } else { keep = false; },
            .slicer => |*d| if (remap.apply(d.track)) |nt| { d.track = nt; } else { keep = false; },
            .lane => |*l| if (remap.apply(l.track)) |nt| { l.track = nt; } else { keep = false; },
            // A multi-lane entry survives a track delete by dropping just
            // the lanes that went with it and remapping the rest; only an
            // entry left with no lanes at all is discarded. Dropping the
            // whole entry on any single hit would throw away the other
            // lanes' snapshots, which are still perfectly restorable.
            .lanes => |*ml| {
                var kept: usize = 0;
                for (ml.lanes.items) |*l| {
                    if (remap.apply(l.track)) |nt| {
                        l.track = nt;
                        ml.lanes.items[kept] = l.*;
                        kept += 1;
                    } else l.deinit(allocator);
                }
                ml.lanes.shrinkRetainingCapacity(kept);
                if (kept == 0) keep = false;
            },
            .sections, .scale, .tuning, .loop, .tempo, .meter, .modulation => {},
            .param_nudge => |*p| if (remap.apply(p.track)) |nt| { p.track = nt; } else { keep = false; },
            inline .sample_bank, .wavetable, .clip_name, .macro_name => |*w| if (remap.apply(w.track)) |nt| { w.track = nt; } else { keep = false; },
            .mod_target => |*m| if (remap.apply(m.track)) |nt| { m.track = nt; } else { keep = false; },
            .swing => |*s| if (remap.apply(s.track)) |nt| { s.track = nt; } else { keep = false; },
            inline .mixer, .rename => |*m| switch (m.target) {
                .track => |t| if (remap.apply(t)) |nt| { m.target = .{ .track = nt }; } else { keep = false; },
                .group => {},
            },
            inline .routing, .track_kind_swap => |*t| if (remap.apply(t.track)) |nt| { t.track = nt; } else { keep = false; },
            .fx => |*f| switch (f.target) {
                .track => |t| if (remap.apply(t)) |nt| { f.target = .{ .track = nt }; } else { keep = false; },
                else => {},
            },
            .track_delete => |*idx| if (remap.apply(idx.*)) |nt| { idx.* = nt; } else { keep = false; },
            // This is a gap at the time of deletion. Newer inserts and
            // deletes unwind first. Shifting the gap loses which side of
            // it an adjacent track used to occupy.
            .track_insert, .drum_split => {},
            // zig fmt: on
        }
        if (!keep) {
            var removed = stack.orderedRemove(i);
            removed.deinit(allocator);
            dropped += 1;
        }
    }
    return dropped;
}

// ---------------------------------------------------------------------------
// Tests

fn melodicEntry(allocator: std.mem.Allocator, track: u16) !Entry {
    const notes = try allocator.alloc(Note, 1);
    notes[0] = .{ .pitch = 60, .start_beat = 0.0, .duration_beat = 1.0 };
    return .{ .melodic = .{ .track = track, .length_beats = 4.0, .notes = notes } };
}

test "push clears the redo branch" {
    const a = std.testing.allocator;
    var h: History = .{};
    defer h.deinit(a);

    h.push(a, try melodicEntry(a, 0));
    var undone = h.popUndo().?;
    h.parkRedo(a, undone);
    _ = &undone;
    try std.testing.expectEqual(@as(usize, 1), h.redo_stack.items.len);

    h.push(a, try melodicEntry(a, 1)); // new edit: redo history is gone
    try std.testing.expectEqual(@as(usize, 0), h.redo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 1), h.undo_stack.items.len);
}

test "undo stack caps at max_entries, dropping the oldest" {
    const a = std.testing.allocator;
    var h: History = .{};
    defer h.deinit(a);

    var i: u16 = 0;
    while (i < max_entries + 8) : (i += 1) h.push(a, try melodicEntry(a, i));
    try std.testing.expectEqual(max_entries, h.undo_stack.items.len);
    // Oldest 8 fell off: the bottom entry is #8.
    try std.testing.expectEqual(@as(u16, 8), h.undo_stack.items[0].melodic.track);
}

test "retarget delete drops the deleted track's entry and shifts later ones down" {
    const a = std.testing.allocator;
    var h: History = .{};
    defer h.deinit(a);

    h.push(a, try melodicEntry(a, 0)); // named track deleted below: dropped
    h.push(a, try melodicEntry(a, 1)); // unaffected: below the deleted index
    h.push(a, try melodicEntry(a, 2)); // shifts down to 1

    const dropped = h.retarget(a, .{ .delete = 0 });
    try std.testing.expectEqual(@as(usize, 1), dropped);
    try std.testing.expectEqual(@as(usize, 2), h.undo_stack.items.len);
    // Original tracks 1 and 2 both shift down by one.
    try std.testing.expectEqual(@as(u16, 0), h.undo_stack.items[0].melodic.track);
    try std.testing.expectEqual(@as(u16, 1), h.undo_stack.items[1].melodic.track);
}

test "retarget shrinks a multi-lane entry without corrupting its allocation" {
    const a = std.testing.allocator;
    var h: History = .{};
    defer h.deinit(a);

    var lanes: std.ArrayListUnmanaged(LaneState) = .empty;
    for ([_]u16{ 0, 1, 2 }) |track| {
        const clips = try a.alloc(Clip, 1);
        clips[0] = Clip.initDrum(0, 4, .{ .step_count = 16 });
        try lanes.append(a, .{ .track = track, .clips = clips });
    }
    h.push(a, .{ .lanes = .{ .lanes = lanes } });

    // Deleting track 1 drops that lane and shifts track 2 down; the entry
    // survives on its two remaining lanes. `deinit` below then frees the
    // list, which is the half that used to be an invalid free.
    try std.testing.expectEqual(@as(usize, 0), h.retarget(a, .{ .delete = 1 }));
    const kept = h.undo_stack.items[0].lanes.lanes.items;
    try std.testing.expectEqual(@as(usize, 2), kept.len);
    try std.testing.expectEqual(@as(u16, 0), kept[0].track);
    try std.testing.expectEqual(@as(u16, 1), kept[1].track);
}

test "retarget swap exchanges two entries' track indices, drops nothing" {
    const a = std.testing.allocator;
    var h: History = .{};
    defer h.deinit(a);

    h.push(a, try melodicEntry(a, 1));
    h.push(a, try melodicEntry(a, 2));

    const dropped = h.retarget(a, .{ .swap = .{ .a = 1, .b = 2 } });
    try std.testing.expectEqual(@as(usize, 0), dropped);
    try std.testing.expectEqual(@as(u16, 2), h.undo_stack.items[0].melodic.track);
    try std.testing.expectEqual(@as(u16, 1), h.undo_stack.items[1].melodic.track);
}

test "retarget on an .fx entry only touches a .track target" {
    const a = std.testing.allocator;
    var h: History = .{};
    defer h.deinit(a);

    h.push(a, .{ .fx = .{ .target = .master, .fx = .{} } });
    h.push(a, .{ .fx = .{ .target = .{ .track = 2 }, .fx = .{} } });

    const dropped = h.retarget(a, .{ .delete = 0 });
    try std.testing.expectEqual(@as(usize, 0), dropped);
    try std.testing.expectEqual(.master, std.meta.activeTag(h.undo_stack.items[0].fx.target));
    try std.testing.expectEqual(@as(u16, 1), h.undo_stack.items[1].fx.target.track);
}
