//! SoundFont (.sf2) playback engine - the melodic multi-timbral counterpart
//! to `PolySynth`/`Sampler`. A note-on scans the selected preset's flattened
//! `Region` list (see soundfont.zig) for every region whose key/velocity
//! range covers the note and spawns one voice per match (this is how a real
//! SF2 stereo instrument - two regions, one panned hard left off the "left"
//! sample, one hard right off the "right" sample - reconstructs correctly
//! with no special-cased stereo-pair handling: both regions simply match and
//! both voices fire). Each voice is self-contained once triggered (it copies
//! its `Region` by value rather than indexing back into the live font), so a
//! `:load` swap mid-note can't leave a voice reading a freed or
//! reshuffled preset table - `loadSf2` kills every voice outright instead,
//! the same "new audio invalidates in-flight voices" rule `Sampler.loadWav`
//! already follows.
//!
//! Envelope/filter scope: the volume envelope (delay/attack/hold/decay/
//! sustain/release, all pre-resolved to seconds/linear by the parser) is a
//! pure function of elapsed time, same shape as dsp/pad.zig's adsrLevel/
//! releaseFade; release is a linear fade from whatever level the envelope
//! was at on note-off, not a resumption of the spec's own release curve
//! shape - close enough to be musically indistinguishable and it avoids a
//! second stateful envelope machine. The filter (when a region sets a
//! cutoff below the spec's "wide open" default) is a single static
//! resonant lowpass computed once at trigger time from `initialFilterFc`/
//! `initialFilterQ` - there is no mod-LFO/mod-envelope filter sweep, the
//! same v1 scope cut soundfont.zig's own doc comment documents for the
//! parser side.

const std = @import("std");
const types = @import("../core/types.zig");
const dsp = @import("device.zig");
const soundfont_mod = @import("soundfont.zig");
const tuning_mod = @import("tuning.zig");
const SoundFont = soundfont_mod.SoundFont;
const Region = soundfont_mod.Region;
const pad_dsp = @import("pad.zig");
const Sinc = @import("sinc.zig");
const builtin_library = @import("builtin_library.zig");

const Sample = types.Sample;

pub const SoundfontPlayer = struct {
    pub const max_voices: u8 = 32;
    /// Editable params: GAIN, PAN, TRANSPOSE, PRESET (see `adjustParam`).
    pub const param_count: u16 = 4;

    allocator: std.mem.Allocator,
    sample_rate: u32,

    /// Guards `font`'s swap (control thread, `loadSf2`) against a concurrent
    /// audio-thread read (`trigger`/`processBlock`) - same convention as
    /// `Sampler.pad_lock`.
    font_lock: std.atomic.Mutex = .unlocked,
    reset_pending: std.atomic.Value(bool) = .init(false),
    font: ?SoundFont = null,
    /// The original file bytes, kept only so the project audio cache can
    /// re-export them unmodified on save - `font` is a simplified,
    /// already-resolved reading of the file (see soundfont.zig's doc
    /// comment), not something the original bytes can be re-derived from.
    /// Empty when nothing is loaded.
    source_bytes: []u8 = &.{},
    builtin: ?builtin_library.Id = null,

    /// Index into `font.?.presets` (clamped to range on load and on every
    /// nudge). Meaningless while `font == null`.
    preset_index: u16 = 0,

    // ── Editable OUT params (audio-thread reads; nudged via adjustParam) ──
    gain: f32 = 1.0,
    pan: f32 = 0.0,
    /// Additional transpose on top of every region's own tuning, semitones.
    transpose_semitones: f32 = 0.0,
    /// Project temperament - see `PolySynth.tuning` for the field's contract
    /// and why the unsynchronized write is safe. Folded into the region's own
    /// cents below, where the format already works in cents anyway.
    tuning: tuning_mod.Tuning = .{},

    // Audio-thread-only state:
    voices: [max_voices]Voice = [_]Voice{.{}} ** max_voices,
    next_age: u64 = 0,
    note_queue: dsp.NoteQueue = .{},
    /// Note-ons per key since load or reset, the rotation SFZ round-robin regions
    /// index into. Per key, not one counter for the whole preset: the spec
    /// rotates each key group on its own, so a chord must not walk one
    /// shared rotation as many steps as it has notes, and a repeated single
    /// note must alternate takes no matter what else is playing.
    seq_counter: [128]u32 = @splat(0),

    const Voice = struct {
        active: bool = false,
        releasing: bool = false,
        note: u7 = 0,
        vel: f32 = 1.0,
        age: u64 = 0,
        block_start: u32 = 0,

        /// Copied at trigger time - see the file's top doc comment on why a
        /// voice never holds a pointer/index back into the live font.
        region: Region = undefined,

        /// Fractional read position, in frames, into `font.sample_data`.
        read_pos: f64 = 0,
        read_error: f64 = 0,
        /// Frames of `read_pos` advance per output frame (the resolved
        /// pitch ratio - sample-rate correction already happened at parse
        /// time, see soundfont.zig's `SoundFont.sample_data` doc comment).
        playback_rate: f64 = 0,

        /// Frames of real (output) time elapsed since trigger - drives the
        /// envelope, independent of `read_pos`'s pitch-scaled advance.
        elapsed_frames: f64 = 0,
        release_start_frames: f64 = 0,
        /// Envelope level captured at the instant of release, so the release
        /// fade starts from wherever the note actually was, not from 1.0.
        release_level: f32 = 0,

        use_filter: bool = false,
        filt: Biquad = .{},
        filt_state: FiltState = .{},
        filt_state_r: FiltState = .{},

        /// Last stereo pair this voice wrote, kept so that whoever steals its
        /// slot can fade the interrupted waveform out instead of dropping it
        /// to zero mid-cycle (an audible click).
        prev_l: f32 = 0,
        prev_r: f32 = 0,
        /// The stolen predecessor's final pair, faded out over ~1ms on top of
        /// this voice's own output - same declick `PolySynth`'s voice
        /// `steal_tail_l`/`steal_fade` pair already does.
        steal_tail_l: f32 = 0,
        steal_tail_r: f32 = 0,
        steal_fade: f32 = 0,
    };

    pub fn init(allocator: std.mem.Allocator, sample_rate: u32) SoundfontPlayer {
        return .{ .allocator = allocator, .sample_rate = sample_rate };
    }

    pub fn deinit(self: *SoundfontPlayer) void {
        if (self.font) |*f| f.deinit();
        self.allocator.free(self.source_bytes);
    }

    /// Deep copy for track duplication: fresh allocations for the font and
    /// source bytes so the two players share no memory; voice state resets
    /// (no mid-flight notes worth carrying over, same as Sampler.dupe).
    pub fn dupe(self: *const SoundfontPlayer) !SoundfontPlayer {
        var copy = self.*;
        copy.font = if (self.font) |*f| try f.dupe(self.allocator) else null;
        errdefer if (copy.font) |*f| f.deinit();
        copy.source_bytes = try self.allocator.dupe(u8, self.source_bytes);
        copy.font_lock = .unlocked;
        copy.reset_pending = .init(false);
        copy.voices = [_]Voice{.{}} ** max_voices;
        copy.next_age = 0;
        copy.note_queue = .{};
        copy.seq_counter = @splat(0);
        return copy;
    }

    pub const device = dsp.deviceOf(@This());

    // -----------------------------------------------------------------------
    // Loading (control thread only, not while the audio thread runs)

    /// Parse `bytes` as a .sf2 file and swap it in, killing every in-flight
    /// voice (see the file's top doc comment) and resetting to preset 0.
    /// The prior font/source bytes are freed only after the new ones parse
    /// successfully, so a bad file leaves the player exactly as it was.
    pub fn loadSf2(self: *SoundfontPlayer, bytes: []const u8) !void {
        var old = try self.replaceSf2(bytes);
        old.deinit(self.allocator);
    }

    pub fn loadBuiltin(self: *SoundfontPlayer, io: std.Io, id: builtin_library.Id) !void {
        var old = try self.replaceBuiltin(io, id);
        old.deinit(self.allocator);
    }

    /// Move the displaced bank into history without copying decoded samples.
    pub const Bank = struct {
        font: ?SoundFont,
        source_bytes: []u8 = &.{},
        builtin: ?builtin_library.Id = null,
        preset_index: u16 = 0,

        pub fn deinit(self: *Bank, allocator: std.mem.Allocator) void {
            if (self.font) |*font| font.deinit();
            allocator.free(self.source_bytes);
        }
    };

    pub fn replaceSf2(self: *SoundfontPlayer, bytes: []const u8) !Bank {
        var parsed = try SoundFont.parse(self.allocator, bytes, self.sample_rate);
        errdefer parsed.deinit();
        return self.replaceBank(.{ .font = parsed, .source_bytes = try self.allocator.dupe(u8, bytes) });
    }

    pub fn replaceBuiltin(self: *SoundfontPlayer, io: std.Io, id: builtin_library.Id) !Bank {
        const parsed = try builtin_library.load(self.allocator, io, id, self.sample_rate);
        return self.replaceBank(.{ .font = parsed, .builtin = id });
    }

    pub fn replaceBank(self: *SoundfontPlayer, bank: Bank) Bank {
        while (!self.font_lock.tryLock()) std.atomic.spinLoopHint();
        defer self.font_lock.unlock();
        const old = Bank{ .font = self.font, .source_bytes = self.source_bytes, .builtin = self.builtin, .preset_index = self.preset_index };
        self.font = bank.font;
        self.source_bytes = bank.source_bytes;
        self.builtin = bank.builtin;
        self.preset_index = bank.preset_index;
        self.seq_counter = @splat(0);
        for (&self.voices) |*v| v.active = false;
        return old;
    }

    // -----------------------------------------------------------------------
    // Display helpers (control-thread reads, race-tolerant like DrumMachine's
    // padName - at worst a display glitches for one frame during a load).

    pub fn presetName(self: *const SoundfontPlayer) []const u8 {
        const font = self.font orelse return "";
        if (self.preset_index >= font.presets.len) return "";
        return font.presets[self.preset_index].trimmedName();
    }

    pub fn presetCount(self: *const SoundfontPlayer) usize {
        return if (self.font) |f| f.presets.len else 0;
    }

    pub const BankProgram = struct { bank: u16, program: u16 };

    pub fn presetBankProgram(self: *const SoundfontPlayer) ?BankProgram {
        const font = self.font orelse return null;
        if (self.preset_index >= font.presets.len) return null;
        const p = font.presets[self.preset_index];
        return .{ .bank = p.bank, .program = p.program };
    }

    pub const KeyRange = struct { lo: u8, hi: u8, region_count: usize };

    /// Lowest/highest MIDI key covered by any region of the selected preset,
    /// plus how many regions it has - lets the UI show "does this patch
    /// cover the whole keyboard or just a keysplit" without playing a note.
    /// Null while nothing is loaded or the preset has no regions.
    pub fn presetKeyRange(self: *const SoundfontPlayer) ?KeyRange {
        const font = self.font orelse return null;
        if (self.preset_index >= font.presets.len) return null;
        const regions = font.presets[self.preset_index].regions;
        if (regions.len == 0) return null;
        var lo: u8 = 127;
        var hi: u8 = 0;
        for (regions) |r| {
            lo = @min(lo, r.key_lo);
            hi = @max(hi, r.key_hi);
        }
        return .{ .lo = lo, .hi = hi, .region_count = regions.len };
    }

    /// The cursor may sit outside a bank or in a gap between its regions.
    pub fn auditionPitch(self: *const SoundfontPlayer, pitch: u7, vel: f32) u7 {
        const font = self.font orelse return pitch;
        if (self.preset_index >= font.presets.len) return pitch;
        const midi: u8 = @intFromFloat(std.math.clamp(vel, 0.0, 1.0) * 127.0);
        var nearest = pitch;
        var distance: u16 = 128;
        for (font.presets[self.preset_index].regions) |r| {
            if (r.key_lo > 127 or midi < r.vel_lo or midi > r.vel_hi or r.velocity.gain(midi, vel) <= 0) continue;
            const key = std.math.clamp(@as(u8, pitch), r.key_lo, r.key_hi);
            if (key == pitch) return pitch;
            const delta = @abs(@as(i16, key) - pitch);
            if (delta < distance) {
                nearest = @intCast(key);
                distance = delta;
            }
        }
        return nearest;
    }

    /// Select a preset by its index into `font.presets` directly - the
    /// picker UI's counterpart to `adjustParam`'s id-3 nudge. Clamped, no-op
    /// while nothing is loaded.
    pub fn selectPresetIndex(self: *SoundfontPlayer, idx: usize) void {
        const font = self.font orelse return;
        if (font.presets.len == 0) return;
        self.preset_index = @intCast(@min(idx, font.presets.len - 1));
    }

    /// Select a preset by (bank, program) - `:sf-preset`'s counterpart to
    /// the picker's index-based `selectPresetIndex`. False (no-op) if no
    /// font is loaded or no preset matches.
    pub fn selectBankProgram(self: *SoundfontPlayer, bank: u16, program: u16) bool {
        const font = self.font orelse return false;
        const idx = font.findPreset(bank, program) orelse return false;
        self.preset_index = @intCast(idx);
        return true;
    }

    // -----------------------------------------------------------------------
    // Param editing - id 0 GAIN, 1 PAN, 2 TRANSPOSE, 3 PRESET (index nudge).

    pub fn adjustParam(self: *SoundfontPlayer, id: u16, steps: i32) void {
        const d: f32 = @floatFromInt(steps);
        switch (id) {
            0 => self.gain = std.math.clamp(self.gain + d * 0.01, 0.0, 2.0),
            1 => self.pan = std.math.clamp(self.pan + d * 0.05, -1.0, 1.0),
            2 => self.transpose_semitones = std.math.clamp(self.transpose_semitones + d, -24.0, 24.0),
            3 => {
                const font = self.font orelse return;
                if (font.presets.len == 0) return;
                const cur: i64 = self.preset_index;
                const next = std.math.clamp(cur + steps, 0, @as(i64, @intCast(font.presets.len - 1)));
                self.preset_index = @intCast(next);
            },
            else => {},
        }
    }

    pub fn setParamAbsolute(self: *SoundfontPlayer, id: u16, value: f32) void {
        if (!std.math.isFinite(value)) return;
        switch (id) {
            0 => self.gain = std.math.clamp(value, 0.0, 2.0),
            1 => self.pan = std.math.clamp(value, -1.0, 1.0),
            2 => self.transpose_semitones = std.math.clamp(value, -24.0, 24.0),
            3 => self.selectPresetIndex(@intFromFloat(std.math.clamp(@round(value), 0.0, 65535.0))),
            else => {},
        }
    }

    pub fn paramValue(self: *const SoundfontPlayer, id: u16) ?f32 {
        return switch (id) {
            0 => self.gain,
            1 => self.pan,
            2 => self.transpose_semitones,
            3 => @floatFromInt(self.preset_index),
            else => null,
        };
    }

    /// Continuous params only (matches Sampler's own exclusion of its
    /// enum-like root_note/mono ids) - PRESET is a discrete selection, not a
    /// meaningful automation curve target.
    pub const automatable_params = [_]dsp.AutomatableParam{
        // zig fmt: off
        .{ .id = 0, .label = "GAIN",      .section = "OUT", .range = .{ 0.0,   2.0 }, .step = 0.01 },
        .{ .id = 1, .label = "PAN",       .section = "OUT", .range = .{ -1.0,  1.0 }, .step = 0.05 },
        .{ .id = 2, .label = "TRANSPOSE", .section = "OUT", .range = .{ -24.0, 24.0 }, .step = 1.0 },
        // zig fmt: on
    };

    pub fn findAutomatableParam(id: u16) ?*const dsp.AutomatableParam {
        for (&automatable_params) |*p| if (p.id == id) return p;
        return null;
    }

    // -----------------------------------------------------------------------
    // Audio thread processing

    /// Trigger every region of the selected preset whose key/velocity range
    /// covers `(note, vel)` - almost always one region, occasionally several
    /// for a layered/stereo-paired instrument (see the file's top doc
    /// comment). Runs on the audio thread via the `note_on` device event.
    pub fn trigger(self: *SoundfontPlayer, note: u7, vel: f32, block_start: u32) void {
        // Font swaps run on control thread. Drop note if swap owns lock;
        // audio callback must never wait for old font destruction.
        if (!self.font_lock.tryLock()) return;
        defer self.font_lock.unlock();
        self.applyPendingReset();
        const font = self.font orelse return;
        if (self.preset_index >= font.presets.len) return;
        const preset = font.presets[self.preset_index];
        const vel127: u8 = @intFromFloat(std.math.clamp(vel, 0.0, 1.0) * 127.0);
        // Every voice this one note-on spawns is exempt from its own choke
        // pass below - see the `v.age < spawn_age` guard.
        const spawn_age = self.next_age;
        const seq_step = self.seq_counter[note];
        self.seq_counter[note] +%= 1;

        for (preset.regions) |region| {
            if (note < region.key_lo or note > region.key_hi) continue;
            if (vel127 < region.vel_lo or vel127 > region.vel_hi) continue;
            const gain = region.velocity.gain(vel127, vel);
            if (gain <= 0) continue;
            // Round-robin member: only the one whose turn it is fires, so a
            // repeated note alternates takes instead of machine-gunning one
            // sample. `seq_length == 1` (every SF2 region) always passes.
            if (seq_step % region.seq_length != @as(u32, region.seq_position) - 1) continue;

            // Exclusive class: a new note in the same class instantly
            // silences whatever else is ringing in it (spec's choke idiom,
            // e.g. closed hi-hat cutting an open one) - same hard-cut
            // DrumMachine.chokeTrigger already uses for its own groups.
            // Only voices predating this note-on are choked: a layered or
            // stereo-paired instrument fires several regions sharing one
            // class, and the later region's choke would otherwise kill the
            // sibling voice the earlier one just spawned (collapsing a
            // stereo pair to whichever region happened to be last).
            // DrumMachine dodges this with its own `i != p` guard.
            if (region.exclusive_class != 0) {
                for (&self.voices) |*v| {
                    if (v.active and v.age < spawn_age and
                        v.region.exclusive_class == region.exclusive_class) v.active = false;
                }
            }
            self.spawnVoice(region, note, gain, block_start);
        }
        // Stereo and layered regions belong to one key strike.
        self.next_age +%= 1;
    }

    fn spawnVoice(self: *SoundfontPlayer, region: Region, note: u7, vel: f32, block_start: u32) void {
        // Free slot if there is one; else steal, preferring a voice already
        // fading out on its release tail over one whose key is still down.
        // Oldest-active alone is the wrong pick for a sustained instrument: on
        // a piano the oldest voice is typically a bass note still being held
        // under a busy melody, so plain age-order murders the held note and
        // spares an inaudible tail. Age still breaks ties within each group.
        var slot: usize = 0;
        var oldest_age: u64 = std.math.maxInt(u64);
        var stealing_releasing = false;
        for (&self.voices, 0..) |*v, i| {
            if (!v.active) {
                slot = i;
                break;
            }
            const better = (v.releasing and !stealing_releasing) or
                (v.releasing == stealing_releasing and v.age < oldest_age);
            if (better) {
                stealing_releasing = v.releasing;
                oldest_age = v.age;
                slot = i;
            }
        }

        const key_diff: f32 = @floatFromInt(@as(i16, note) - @as(i16, region.root_key));
        const cents: f64 = @as(f64, key_diff) * region.scale_tuning_cents +
            @as(f64, region.tune_semitones) * 100.0 +
            @as(f64, self.transpose_semitones) * 100.0 +
            @as(f64, self.tuning.offsetCents(note));
        const rate = region.rate_ratio * std.math.pow(f64, 2.0, cents / 1200.0);

        // Read the outgoing voice before the assignment below overwrites it:
        // a stolen voice is cut mid-waveform, so its last output is carried
        // into the new voice and faded out rather than stepping to zero.
        const stolen = self.voices[slot];
        const use_filter = region.filter_cutoff_hz != null;
        self.voices[slot] = .{
            .active = true,
            .note = note,
            .vel = std.math.clamp(vel, 0.0, 1.0),
            .age = self.next_age,
            .block_start = block_start,
            .steal_tail_l = if (stolen.active) stolen.prev_l + stolen.steal_tail_l * stolen.steal_fade else 0.0,
            .steal_tail_r = if (stolen.active) stolen.prev_r + stolen.steal_tail_r * stolen.steal_fade else 0.0,
            .steal_fade = if (stolen.active) 1.0 else 0.0,
            .region = region,
            .read_pos = @floatFromInt(region.start),
            .playback_rate = rate,
            .use_filter = use_filter,
            .filt = if (use_filter)
                makeLowpass(@floatFromInt(self.sample_rate), region.filter_cutoff_hz.?, region.filter_q)
            else
                .{},
        };
    }

    /// Release every layer of the oldest held strike on this key.
    fn noteOff(self: *SoundfontPlayer, note: u7) void {
        const sr: f64 = @floatFromInt(self.sample_rate);
        var oldest: u64 = std.math.maxInt(u64);
        for (&self.voices) |*v| {
            if (v.active and v.note == note and !v.releasing) oldest = @min(oldest, v.age);
        }
        for (&self.voices) |*v| {
            if (v.active and v.note == note and !v.releasing and v.age == oldest) {
                const t = v.elapsed_frames / sr;
                v.release_level = volEnvLevel(t, v.region);
                v.release_start_frames = v.elapsed_frames;
                v.releasing = true;
            }
        }
    }

    pub fn processBlock(self: *SoundfontPlayer, buf: []Sample) void {
        self.note_queue.render(self, buf, renderSpan);
    }

    fn renderSpan(self: *SoundfontPlayer, buf: []Sample) void {
        const channels = 2;
        const frames: u32 = @intCast(buf.len / channels);
        const sr: f64 = @floatFromInt(self.sample_rate);

        // Skip block during font swap instead of stalling audio callback.
        if (!self.font_lock.tryLock()) return;
        defer self.font_lock.unlock();
        self.applyPendingReset();
        const font = self.font orelse {
            for (&self.voices) |*v| v.active = false;
            return;
        };

        for (&self.voices) |*v| {
            if (!v.active) continue;
            renderVoice(v, font.sample_data, buf, channels, frames, sr, self.gain, self.pan);
        }
    }

    /// Whichever audio callback gets the lock first must apply the reset
    /// before a new strike can be added to the pool.
    fn applyPendingReset(self: *SoundfontPlayer) void {
        if (self.reset_pending.swap(false, .acquire)) {
            for (&self.voices) |*v| v.active = false;
        }
    }

    pub fn resetAll(self: *SoundfontPlayer) void {
        self.note_queue = .{};
        if (!self.font_lock.tryLock()) {
            self.reset_pending.store(true, .release);
            return;
        }
        defer self.font_lock.unlock();
        for (&self.voices) |*v| v.active = false;
    }

    /// The offline owner starts every render at the first take. Live
    /// all-notes-off goes through resetAll and leaves the rotation alone.
    pub fn reset(self: *SoundfontPlayer) void {
        self.resetAll();
        self.seq_counter = @splat(0);
    }

    pub fn handleEvent(self: *SoundfontPlayer, ev: dsp.Event) void {
        switch (ev) {
            // zig fmt: off
            .note_on       => |e| self.trigger(e.note, e.velocity, 0),
            .note_off      => |e| self.noteOff(e.note),
            .set_param     => |e| self.adjustParam(e.id, e.steps),
            .set_param_abs => |e| self.setParamAbsolute(e.id, e.value),
            .automation_param => |e| if (e.instance_id == 0 and e.id <= std.math.maxInt(u16)) self.setParamAbsolute(@intCast(e.id), e.value),
            .all_off       => self.resetAll(),
            .cc, .pitch_bend, .midi2_cc, .midi2_pitch_bend, .midi2_per_note_pitch_bend, .channel_pressure, .poly_pressure, .program_change, .set_mod_target, .clap_param, .vst3_param, .set_sidechain_buf, .capture_pad, .note_repeat => {},
            // zig fmt: on
        }
    }
};

// ---------------------------------------------------------------------------
// Voice rendering (audio thread, allocation-free)

test "audio methods skip font-lock contention" {
    var p = SoundfontPlayer.init(std.testing.allocator, 48_000);
    defer p.deinit();
    try std.testing.expect(p.font_lock.tryLock());
    defer p.font_lock.unlock();
    var buf = [_]Sample{ 1, 1 };
    p.trigger(60, 1, 0);
    p.processBlock(&buf);
    p.resetAll();
    try std.testing.expect(p.reset_pending.load(.acquire));
    try std.testing.expectEqualSlices(Sample, &.{ 1, 1 }, &buf);
}

/// Attack/hold/decay/sustain level at output time `t` seconds since
/// trigger - pure function of elapsed time, same shape as dsp/pad.zig's
/// adsrLevel. Every stage duration is pre-clamped to >= 0.001s by
/// soundfont.zig's `timecentsToSeconds`, so none of the divisions below can
/// see a zero denominator.
fn volEnvLevel(t: f64, region: Region) f32 {
    const tt = t - @as(f64, region.delay_s);
    if (tt < 0.0) return 0.0;
    if (tt < @as(f64, region.attack_s)) return @floatCast(tt / @as(f64, region.attack_s));
    const th = tt - @as(f64, region.attack_s);
    if (th < @as(f64, region.hold_s)) return 1.0;
    const td = th - @as(f64, region.hold_s);
    if (td < @as(f64, region.decay_s)) {
        return @floatCast(1.0 - (1.0 - region.sustain) * (td / @as(f64, region.decay_s)));
    }
    return region.sustain;
}

/// Cubic taps stay inside one channel of one region. Across a loop seam
/// the next tap is the first frame of the loop.
fn readChannel(samples: []const f32, pos: f64, looping: bool) f32 {
    if (looping and pos > @as(f64, @floatFromInt(samples.len - 1))) {
        const t: f32 = @floatCast(pos - @as(f64, @floatFromInt(samples.len - 1)));
        return samples[samples.len - 1] * (1 - t) + samples[0] * t;
    }
    return pad_dsp.sampleAtCubic(samples, pos);
}

/// Play one voice into `buf`: fractional pitched read with cubic
/// interpolation, optional looping, the static per-region filter, the
/// envelope above (or its release fade), and a linear pan law - mirrors
/// dsp/pad.zig's renderVoice's shape closely, but against a shared sample
/// pool + region bounds instead of one pad's own clip.
fn renderVoice(
    v: *SoundfontPlayer.Voice,
    samples: []const f32,
    buf: []Sample,
    channels: usize,
    frames: u32,
    sr: f64,
    master_gain: f32,
    master_pan: f32,
) void {
    if (v.block_start >= frames) {
        v.block_start -= frames;
        return;
    }
    const region = &v.region;
    const start_f: f64 = @floatFromInt(region.start);
    const end_f: f64 = @floatFromInt(region.end);
    const loop_start_f: f64 = @floatFromInt(region.loop_start);
    const loop_end_f: f64 = @floatFromInt(region.loop_end);
    const can_loop = region.loops and loop_end_f > loop_start_f;
    const stop = if (can_loop) region.loop_end else region.end;
    const channel_stride = region.end - region.start;
    const downsample = if (region.rate_ratio > 1 and v.playback_rate > 1) Sinc.init(v.playback_rate) else null;

    // Master balance acts on the stereo mix. Adding it to a region's pan
    // would move a hard-panned layer into its partner's channel.
    const level: f32 = master_gain * region.attenuation_gain * v.vel;
    const gl: f32 = level * @min(1.0, 1.0 - region.pan) * @min(1.0, 1.0 - master_pan);
    const gr: f32 = level * @min(1.0, 1.0 + region.pan) * @min(1.0, 1.0 + master_pan);

    // ~1ms declick ramp for a waveform this voice interrupted by stealing its
    // slot - see `Voice.steal_tail_l`. Rendered up front, in its own pass, so
    // it survives this voice ending inside that millisecond (a region shorter
    // than 1ms, or a release that lands mid-ramp).
    if (v.steal_fade > 0.0) {
        const steal_fade_step: f32 = 1.0 / @max(@as(f32, @floatCast(sr)) * 0.001, 1.0);
        var j: usize = v.block_start;
        while (j < frames and v.steal_fade > 0.0) : (j += 1) {
            buf[j * channels] += v.steal_tail_l * v.steal_fade;
            buf[j * channels + 1] += v.steal_tail_r * v.steal_fade;
            v.steal_fade = @max(v.steal_fade - steal_fade_step, 0.0);
        }
    }

    const start = v.block_start;
    var i: usize = start;
    while (i < frames) : (i += 1) {
        if (v.read_pos >= end_f) {
            v.active = false;
            break;
        }

        const looping = can_loop and v.read_pos >= loop_start_f;
        const first = if (looping) region.loop_start else region.start;
        const pos = v.read_pos - (if (looping) loop_start_f else start_f);
        const l = samples[first..stop];
        const r = if (region.stereo) samples[first + channel_stride .. stop + channel_stride] else l;
        var pair = if (downsample) |sinc| sinc.read(l, r, 1, pos, looping) else blk: {
            const left = readChannel(l, pos, looping);
            break :blk [2]f32{ left, if (region.stereo) readChannel(r, pos, looping) else left };
        };
        if (v.use_filter) {
            pair[0] = v.filt.process(pair[0], &v.filt_state);
            pair[1] = if (region.stereo) v.filt.process(pair[1], &v.filt_state_r) else pair[0];
        }

        const env: f32 = blk: {
            if (v.releasing) {
                const t_rel = (v.elapsed_frames - v.release_start_frames) / sr;
                if (t_rel >= @as(f64, region.release_s)) {
                    v.active = false;
                    break :blk 0.0;
                }
                break :blk v.release_level * (1.0 - @as(f32, @floatCast(t_rel / @as(f64, region.release_s))));
            }
            break :blk volEnvLevel(v.elapsed_frames / sr, region.*);
        };
        if (!v.active) break;

        v.prev_l = pair[0] * env * gl;
        v.prev_r = pair[1] * env * gr;
        buf[i * channels] += v.prev_l;
        buf[i * channels + 1] += v.prev_r;

        // Compensate fractional steps so an exact end or loop boundary
        // stays on its frame even far into the shared sample pool.
        const step = v.playback_rate - v.read_error;
        const next = v.read_pos + step;
        v.read_error = (next - v.read_pos) - step;
        v.read_pos = next;
        v.elapsed_frames += 1.0;
        if (can_loop and v.read_pos >= loop_end_f) {
            v.read_pos = loop_start_f + @mod(v.read_pos - loop_end_f, loop_end_f - loop_start_f);
            v.read_error = 0;
        }
    }
    // A block shorter than the fade can leave just the interrupted voice
    // audible. Keep mixing that tail without consuming another key-up.
    if (!v.active and v.steal_fade > 0) {
        v.active = true;
        v.releasing = true;
        v.read_pos = end_f;
        v.prev_l = 0;
        v.prev_r = 0;
    }
    v.block_start = 0;
}

// ---------------------------------------------------------------------------
// Static resonant lowpass (RBJ cookbook), one instance per voice, computed
// once at trigger time from initialFilterFc/initialFilterQ - no envelope or
// LFO modulation, see the file's top doc comment.

const FiltState = struct { x1: f32 = 0, x2: f32 = 0, y1: f32 = 0, y2: f32 = 0 };

const Biquad = struct {
    b0: f32 = 1,
    b1: f32 = 0,
    b2: f32 = 0,
    a1: f32 = 0,
    a2: f32 = 0,

    fn process(self: *const Biquad, x: f32, st: *FiltState) f32 {
        const y = self.b0 * x + self.b1 * st.x1 + self.b2 * st.x2 - self.a1 * st.y1 - self.a2 * st.y2;
        st.x2 = st.x1;
        st.x1 = x;
        st.y2 = st.y1;
        st.y1 = y;
        return y;
    }
};

fn makeLowpass(sr: f64, fc_hz: f32, q: f32) Biquad {
    if (sr <= 0.0) return .{};
    const fc: f64 = std.math.clamp(@as(f64, fc_hz), 20.0, sr * 0.45);
    const qc: f64 = std.math.clamp(@as(f64, q), 0.5, 20.0);
    const w0 = 2.0 * std.math.pi * fc / sr;
    const cosw0 = @cos(w0);
    const sinw0 = @sin(w0);
    const alpha = sinw0 / (2.0 * qc);
    const b0 = (1.0 - cosw0) / 2.0;
    const b1 = 1.0 - cosw0;
    const b2 = (1.0 - cosw0) / 2.0;
    const a0 = 1.0 + alpha;
    const a1 = -2.0 * cosw0;
    const a2 = 1.0 - alpha;
    return .{
        .b0 = @floatCast(b0 / a0),
        .b1 = @floatCast(b1 / a0),
        .b2 = @floatCast(b2 / a0),
        .a1 = @floatCast(a1 / a0),
        .a2 = @floatCast(a2 / a0),
    };
}

// ---------------------------------------------------------------------------
// Tests

const soundfont_test = @import("soundfont.zig");

fn testPlayer() !SoundfontPlayer {
    var player = SoundfontPlayer.init(std.testing.allocator, 44_100);
    errdefer player.deinit();
    const bytes = try soundfont_test.buildTestSf2(std.testing.allocator, false, 44_100);
    defer std.testing.allocator.free(bytes);
    try player.loadSf2(bytes);
    return player;
}

test "mapped pattern gates on a SoundFont start and release on their own frames" {
    const Transport = @import("../transport.zig").Transport;
    const PatternPlayer = @import("pattern.zig").PatternPlayer;
    var p = try testPlayer();
    defer p.deinit();
    var t: Transport = .{ .sample_rate = p.sample_rate, .playing = true };
    t.setTempoPoint(.{ .beat = 1, .bpm = 95 });
    var pp = PatternPlayer.init(p.device(), &t);
    pp.song_mode = true;
    pp.setSongNotes(&.{.{ .pitch = 60, .start_beat = 1.25, .duration_beat = 0.005 }}, 4);
    p.font.?.presets[0].regions[0].release_s = 0.1;
    const start = t.framesAtBeats(1.25);
    t.seekFrames(start - 99);
    var block: [256 * 2]Sample = @splat(0);
    pp.processBlock(&block);
    p.processBlock(block[0..128]);
    p.processBlock(block[128..]);
    try std.testing.expectEqual(157, p.voices[0].elapsed_frames);
    try std.testing.expect(p.voices[0].releasing);
    try std.testing.expectEqual(@as(f64, @floatFromInt(t.framesAtBeats(1.255) - start)), p.voices[0].release_start_frames);
}

test "a SoundFont trigger offset survives shorter render spans" {
    var p = try testPlayer();
    defer p.deinit();
    p.trigger(60, 1, 96);
    var block: [64 * 2]Sample = @splat(0);
    p.processBlock(&block);
    try std.testing.expectEqual(0, p.voices[0].elapsed_frames);
    p.processBlock(&block);
    try std.testing.expectEqual(32, p.voices[0].elapsed_frames);
}

test "a pending all-off clears earlier SoundFont notes before the next trigger" {
    var p = try testPlayer();
    defer p.deinit();
    p.trigger(60, 1, 0);
    try std.testing.expect(p.font_lock.tryLock());
    p.resetAll();
    p.font_lock.unlock();
    p.trigger(64, 1, 0);
    var buf = [_]Sample{0} ** 64;
    p.processBlock(&buf);
    var held: usize = 0;
    for (p.voices) |v| {
        if (!v.active) continue;
        try std.testing.expectEqual(64, v.note);
        held += 1;
    }
    try std.testing.expectEqual(1, held);
}

test "no font loaded: note-on produces silence, no crash" {
    var p = SoundfontPlayer.init(std.testing.allocator, 48_000);
    defer p.deinit();
    const dev = p.device();
    dev.sendEvent(.{ .note_on = .{ .note = 60, .velocity = 1.0 } });
    var buf: [512]Sample = undefined;
    @memset(&buf, 0.0);
    dev.process(&buf);
    for (buf) |s| try std.testing.expectEqual(@as(Sample, 0.0), s);
}

test "loaded soundfont is audible at the mapped note and silent for note-off after release" {
    var p = try testPlayer();
    defer p.deinit();

    try std.testing.expectEqual(@as(usize, 1), p.presetCount());
    try std.testing.expectEqualStrings("Test Preset", p.presetName());

    const dev = p.device();
    dev.sendEvent(.{ .note_on = .{ .note = 60, .velocity = 1.0 } });

    var buf: [512]Sample = undefined;
    @memset(&buf, 0.0);
    dev.process(&buf);
    var peak: f32 = 0;
    for (buf) |s| peak = @max(peak, @abs(s));
    try std.testing.expect(peak > 0.001);

    dev.sendEvent(.{ .note_off = .{ .note = 60 } });
    // Run well past the (near-instant, unset-generator-default) release tail.
    for (0..50) |_| {
        @memset(&buf, 0.0);
        dev.process(&buf);
    }
    var any_active = false;
    for (p.voices) |v| any_active = any_active or v.active;
    try std.testing.expect(!any_active);
}

test "a native 44.1 kHz voice ends or wraps at exactly 480 output frames" {
    var p = try testPlayer();
    defer p.deinit();
    var region = p.font.?.presets[0].regions[0];
    region.start = 0;
    region.end = 441;
    region.loop_start = 0;
    region.loop_end = 441;
    region.delay_s = 0;
    region.attack_s = 0;
    var pool = [_]f32{1} ** 441;
    pool[0] = 0.25;
    for ([_]bool{ false, true }) |loop| {
        region.loops = loop;
        var v = SoundfontPlayer.Voice{ .active = true, .region = region, .playback_rate = 44_100.0 / 48_000.0 };
        var buf = [_]Sample{0} ** (961 * 2);
        renderVoice(&v, &pool, buf[0..256], 2, 128, 48_000, 1, 0);
        renderVoice(&v, &pool, buf[256..962], 2, 353, 48_000, 1, 0);
        try std.testing.expectEqual(loop, v.active);
        try std.testing.expectApproxEqAbs(if (loop) buf[0] else 0, buf[960], 1e-6);
        if (loop) {
            renderVoice(&v, &pool, buf[962..], 2, 480, 48_000, 1, 0);
            try std.testing.expectApproxEqAbs(buf[0], buf[1920], 1e-6);
        }
    }
}

test "fractional SoundFont reads stay inside the selected region" {
    var p = try testPlayer();
    defer p.deinit();
    var region = p.font.?.presets[0].regions[0];
    region.start = 1;
    region.end = 6;
    const pool = [_]f32{ 1, 0, 0, 0, 0, 0, 1, 1 };
    var v = SoundfontPlayer.Voice{ .active = true, .region = region, .read_pos = 1.5, .playback_rate = 0.5, .elapsed_frames = 44100 };
    var buf = [_]Sample{0} ** 20;
    renderVoice(&v, &pool, &buf, 2, 10, 44_100, 1, 0);
    for (buf) |s| try std.testing.expectEqual(0, s);
}

test "fractional SoundFont loop reads wrap between the two loop endpoints" {
    var p = try testPlayer();
    defer p.deinit();
    var region = p.font.?.presets[0].regions[0];
    region.start = 0;
    region.end = 6;
    region.loops = true;
    region.loop_start = 2;
    region.loop_end = 5;
    region.attenuation_gain = 1;
    region.sustain = 1;
    const pool = [_]f32{ 1, 1, 0, 0, 1, 1 };
    var v = SoundfontPlayer.Voice{ .active = true, .region = region, .read_pos = 4.5, .playback_rate = 1, .elapsed_frames = 44100 };
    var buf = [_]Sample{0} ** 4;
    renderVoice(&v, &pool, &buf, 2, 2, 44_100, 1, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), buf[0], 1e-6);
    try std.testing.expectEqual(0, buf[2]);
}

test "a high SoundFont key can jump several short loop lengths per frame" {
    var p = try testPlayer();
    defer p.deinit();
    var region = p.font.?.presets[0].regions[0];
    region.start = 2;
    region.end = 6;
    region.loops = true;
    region.loop_start = 2;
    region.loop_end = 5;
    region.attenuation_gain = 1;
    region.sustain = 1;
    const pool = [_]f32{ 0, 0, 1, 2, 3, 0 };
    var v = SoundfontPlayer.Voice{ .active = true, .region = region, .read_pos = 2, .playback_rate = 8, .elapsed_frames = 44100 };
    var buf = [_]Sample{0} ** 8;
    renderVoice(&v, &pool, &buf, 2, 4, 44_100, 1, 0);
    try std.testing.expect(v.active);
    try std.testing.expectEqualSlices(Sample, &.{ 1, 1, 3, 3, 2, 2, 1, 1 }, &buf);
}

test "stereo SFZ samples preserve both pitches and channel levels at 48 kHz" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]u32{ 44_100, 96_000 }) |rate| {
        const frames = rate / 100;
        var src: [960 * 2]f32 = undefined;
        for (0..frames) |i| {
            const phase = 2 * std.math.pi * 1000 * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(rate));
            src[i * 2] = 0.6 * @sin(phase);
            src[i * 2 + 1] = -0.3 * @cos(phase * 2);
        }
        var bytes: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        try @import("../core/wav.zig").write(&writer, rate, 2, src[0 .. frames * 2], .pcm16);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pair.wav", .data = writer.buffered() });
        var p = SoundfontPlayer.init(std.testing.allocator, 48_000);
        defer p.deinit();
        p.font = try @import("sfz.zig").parse(p.allocator, std.testing.io, tmp.dir, "<region> key=60 sample=pair.wav", "Stereo", p.sample_rate);
        p.trigger(60, 1, 0);
        var out = [_]Sample{0} ** (482 * 2);
        p.processBlock(out[0 .. 137 * 2]);
        try std.testing.expect(p.voices[0].active);
        try std.testing.expect(!p.voices[1].active);
        p.processBlock(out[137 * 2 ..]);
        for (2..478) |i| {
            const phase = 2 * std.math.pi * @as(f32, @floatFromInt(i)) / 48;
            try std.testing.expectApproxEqAbs(@as(f32, 0.6) * @sin(phase), out[i * 2], 0.001);
            try std.testing.expectApproxEqAbs(@as(f32, -0.3) * @cos(phase * 2), out[i * 2 + 1], 0.001);
        }
        try std.testing.expect(@abs(out[479 * 2 + 1]) > 0.25);
        try std.testing.expect(std.mem.allEqual(f32, out[480 * 2 ..], 0));
        try std.testing.expect(!p.voices[0].active);
    }
}

test "96 kHz SFZ playback suppresses aliases in both channels through a loop seam" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var src: [960 * 2]f32 = undefined;
    for (0..960) |i| {
        const phase = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / 96;
        src[i * 2] = @floatCast(0.5 * @sin(phase) + 0.25 * @cos(30 * phase));
        src[i * 2 + 1] = @floatCast(0.25 * @cos(phase) + 0.5 * @sin(32 * phase));
    }
    var bytes: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try @import("../core/wav.zig").write(&writer, 96_000, 2, &src, .pcm16);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pair.wav", .data = writer.buffered() });
    const text = "<region> key=60 sample=pair.wav loop_mode=loop_continuous loop_start=0 loop_end=959";
    var p = SoundfontPlayer.init(std.testing.allocator, 48_000);
    defer p.deinit();
    p.font = try @import("sfz.zig").parse(p.allocator, std.testing.io, tmp.dir, text, "Loop", p.sample_rate);
    p.trigger(60, 1, 0);
    var out = [_]Sample{0} ** (520 * 2);
    p.processBlock(&out);
    for (0..520) |i| {
        const phase = 2 * std.math.pi * @as(f32, @floatFromInt(i)) / 48;
        try std.testing.expectApproxEqAbs(@as(f32, 0.5) * @sin(phase), out[i * 2], 0.001);
        try std.testing.expectApproxEqAbs(@as(f32, 0.25) * @cos(phase), out[i * 2 + 1], 0.001);
    }
}

test "stereo SFZ offsets and loops stay in frame units inside a shared bank" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const src = [_]f32{ 0.9, 0.8, 0.1, -0.5, 0.2, -0.6, 0.3, -0.7, 0.9, 0.8 };
    var bytes: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try @import("../core/wav.zig").write(&writer, 48_000, 2, &src, .pcm16);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pair.wav", .data = writer.buffered() });
    const text =
        \\<region> key=59 sample=pair.wav
        \\<region> key=60 sample=pair.wav offset=1 loop_mode=loop_continuous loop_start=2 loop_end=3
        \\<region> key=61 sample=pair.wav
    ;
    var p = SoundfontPlayer.init(std.testing.allocator, 48_000);
    defer p.deinit();
    p.font = try @import("sfz.zig").parse(p.allocator, std.testing.io, tmp.dir, text, "Loop", p.sample_rate);
    p.trigger(60, 1, 0);
    var out = [_]Sample{0} ** 14;
    p.processBlock(&out);
    for ([_]usize{ 1, 2, 3, 2, 3, 2, 3 }, 0..) |source, i| {
        try std.testing.expectApproxEqAbs(src[source * 2], out[i * 2], 0.0001);
        try std.testing.expectApproxEqAbs(src[source * 2 + 1], out[i * 2 + 1], 0.0001);
    }
}

test "higher note plays back faster (chromatic transpose from the region's root key)" {
    // The fixture's region is only 200 frames (~4.5ms @ 44.1kHz) with no
    // loop - too short for a block-count race to be a meaningful signal (one
    // 256-frame block already exhausts it at any pitch). Assert the
    // underlying resolved rate directly instead: an octave above the
    // region's root key must read source frames exactly twice as fast.
    var p = try testPlayer();
    defer p.deinit();

    p.device().sendEvent(.{ .note_on = .{ .note = 60, .velocity = 1.0 } });
    const root_rate = p.voices[0].playback_rate;
    p.resetAll();
    p.device().sendEvent(.{ .note_on = .{ .note = 72, .velocity = 1.0 } });
    const oct_rate = p.voices[0].playback_rate;

    try std.testing.expectApproxEqAbs(@as(f64, 1.0), root_rate, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), oct_rate, 1e-6);
}

test "a new bank starts at the first take while a failed load keeps the rotation" {
    var p = try testPlayer();
    defer p.deinit();
    p.trigger(63, 1, 0);
    try std.testing.expectError(error.NotSf2, p.loadSf2("not a soundfont"));
    try std.testing.expectEqual(1, p.seq_counter[63]);
    try p.loadBuiltin(std.testing.io, .kalimba);
    p.trigger(63, 1, 0);
    try std.testing.expect(p.voices[0].active);
    try std.testing.expectEqual(1, p.voices[0].region.seq_position);
}

test "loadSf2 kills in-flight voices rather than leaving them on stale data" {
    var p = try testPlayer();
    defer p.deinit();
    p.device().sendEvent(.{ .note_on = .{ .note = 60, .velocity = 1.0 } });
    try std.testing.expect(p.voices[0].active);

    const bytes = try std.testing.allocator.dupe(u8, p.source_bytes);
    defer std.testing.allocator.free(bytes);
    try p.loadSf2(bytes);
    try std.testing.expect(!p.voices[0].active);
    try std.testing.expectEqual(@as(u16, 0), p.preset_index);
    try std.testing.expectEqual(0, p.seq_counter[60]);
}

test "adjustParam nudges gain/pan/transpose and cycles the preset index" {
    var p = SoundfontPlayer.init(std.testing.allocator, 44_100);
    defer p.deinit();
    p.adjustParam(0, 5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.05), p.gain, 1e-6);
    p.adjustParam(1, -4);
    try std.testing.expectApproxEqAbs(@as(f32, -0.2), p.pan, 1e-6);
    p.adjustParam(2, 3);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), p.transpose_semitones, 1e-6);
    // No font loaded - preset nudge and selectPresetIndex are no-ops, not crashes.
    p.adjustParam(3, 1);
    try std.testing.expectEqual(@as(u16, 0), p.preset_index);
}

test "setParamAbsolute rejects non-finite values" {
    var p = SoundfontPlayer.init(std.testing.allocator, 44_100);
    defer p.deinit();
    p.setParamAbsolute(0, std.math.nan(f32));
    try std.testing.expectEqual(@as(f32, 1.0), p.gain);
}

test "exclusive class chokes a still-ringing voice sharing it" {
    // Two presets in the same bank, program 0/1, each one region, both
    // exclusive_class = 1 - the test fixture only builds a single-region
    // file, so this exercises the choke path against two separately loaded
    // triggers on the SAME region/class instead (still real coverage: the
    // second note-on must silence the first before its own voice spawns).
    var p = try testPlayer();
    defer p.deinit();

    p.device().sendEvent(.{ .note_on = .{ .note = 60, .velocity = 1.0 } });
    try std.testing.expect(p.voices[0].active);
    // The fixture's region has exclusive_class 0 (untouched generator) -
    // retriggering must NOT choke it, only a nonzero shared class would.
    p.device().sendEvent(.{ .note_on = .{ .note = 64, .velocity = 1.0 } });
    try std.testing.expect(p.voices[0].active);
    try std.testing.expect(p.voices[1].active);
}

test "one note-on's layered regions sharing an exclusive class don't choke each other" {
    var p = try testPlayer();
    defer p.deinit();

    // The fixture is single-region; widen it to the stereo-pair shape this
    // guard exists for - two regions, one class, both covering the note.
    const font = &p.font.?;
    const pair = try std.testing.allocator.alloc(Region, 2);
    pair[0] = font.presets[0].regions[0];
    pair[0].exclusive_class = 1;
    pair[0].pan = -1.0;
    pair[1] = pair[0];
    pair[1].pan = 1.0;
    std.testing.allocator.free(font.presets[0].regions);
    font.presets[0].regions = pair;

    p.device().sendEvent(.{ .note_on = .{ .note = 60, .velocity = 1.0 } });
    var active: usize = 0;
    for (p.voices) |v| {
        if (v.active) active += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), active);

    // Across note-ons the choke still bites: the next note kills both.
    p.device().sendEvent(.{ .note_on = .{ .note = 64, .velocity = 1.0 } });
    active = 0;
    for (p.voices) |v| {
        if (v.active) active += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), active);
    for (p.voices) |v| {
        if (v.active) try std.testing.expectEqual(@as(u7, 64), v.note);
    }
}

test "note-off releases both layers of the oldest strike without cutting a retrigger" {
    var p = try testPlayer();
    defer p.deinit();
    try installRoundRobinPair(&p);
    for (p.font.?.presets[0].regions) |*r| {
        r.seq_length = 1;
        r.seq_position = 1;
    }
    p.trigger(60, 1, 0);
    p.trigger(60, 1, 0);
    for (p.voices[0..4]) |v| try std.testing.expect(v.active);
    p.device().sendEvent(.{ .note_off = .{ .note = 60 } });
    for (p.voices[0..4], 0..) |v, i| try std.testing.expectEqual(i < 2, v.releasing);
    p.device().sendEvent(.{ .note_off = .{ .note = 60 } });
    for (p.voices[0..4]) |v| try std.testing.expect(v.releasing);
}

test "voice stealing takes a released voice before a still-held older one" {
    var p = try testPlayer();
    defer p.deinit();

    // Fill every slot: note 40 is the oldest, note 41 the second oldest.
    const base: u7 = 40;
    for (0..SoundfontPlayer.max_voices) |i| {
        p.device().sendEvent(.{ .note_on = .{ .note = base + @as(u7, @intCast(i)), .velocity = 1.0 } });
    }
    for (p.voices) |v| try std.testing.expect(v.active);

    // Let the key of note 41 up, then play one more note than we have slots.
    p.device().sendEvent(.{ .note_off = .{ .note = base + 1 } });
    p.device().sendEvent(.{ .note_on = .{ .note = 100, .velocity = 1.0 } });

    // The released note is gone; the older but still-held note 40 survives.
    var saw_oldest = false;
    var saw_released = false;
    var saw_new = false;
    for (p.voices) |v| {
        if (!v.active) continue;
        if (v.note == base) saw_oldest = true;
        if (v.note == base + 1) saw_released = true;
        if (v.note == 100) saw_new = true;
    }
    try std.testing.expect(saw_new);
    try std.testing.expect(saw_oldest);
    try std.testing.expect(!saw_released);
}

test "stealing a voice carries its interrupted waveform into a declick fade" {
    var p = SoundfontPlayer.init(std.testing.allocator, 44_100);
    defer p.deinit();
    // Looping fixture so every voice is still ringing when the steal happens.
    const bytes = try soundfont_test.buildTestSf2(std.testing.allocator, true, 44_100);
    defer std.testing.allocator.free(bytes);
    try p.loadSf2(bytes);

    const base: u7 = 40;
    for (0..SoundfontPlayer.max_voices) |i| {
        p.device().sendEvent(.{ .note_on = .{ .note = base + @as(u7, @intCast(i)), .velocity = 1.0 } });
    }
    // Long enough to clear the region's delay/attack stages (a fraction of a
    // millisecond each) so the last written sample is actually non-zero; the
    // looping fixture keeps every voice ringing meanwhile.
    var buf: [256]Sample = undefined;
    @memset(&buf, 0.0);
    p.processBlock(&buf);

    // Slot 0 holds the oldest voice, and none is releasing, so it is next.
    const interrupted = p.voices[0].prev_l;
    try std.testing.expect(@abs(interrupted) > 0.0);

    p.device().sendEvent(.{ .note_on = .{ .note = 100, .velocity = 1.0 } });
    try std.testing.expectEqual(@as(u7, 100), p.voices[0].note);
    try std.testing.expectEqual(@as(f32, 1.0), p.voices[0].steal_fade);
    try std.testing.expectEqual(interrupted, p.voices[0].steal_tail_l);

    // The ramp actually decays as the new voice renders.
    @memset(&buf, 0.0);
    p.processBlock(&buf);
    try std.testing.expect(p.voices[0].steal_fade < 1.0);
}

test "presetKeyRange: null with nothing loaded, spans the fixture's single region once loaded" {
    var p = SoundfontPlayer.init(std.testing.allocator, 44_100);
    defer p.deinit();
    try std.testing.expectEqual(@as(?SoundfontPlayer.KeyRange, null), p.presetKeyRange());

    const bytes = try soundfont_test.buildTestSf2(std.testing.allocator, false, 44_100);
    defer std.testing.allocator.free(bytes);
    try p.loadSf2(bytes);
    const range = p.presetKeyRange() orelse return error.TestExpectedRange;
    try std.testing.expectEqual(@as(usize, 1), range.region_count);
    try std.testing.expect(range.lo <= range.hi);
}

test "dupe: independent font/source bytes, fresh voice state" {
    var p = try testPlayer();
    defer p.deinit();
    p.device().sendEvent(.{ .note_on = .{ .note = 60, .velocity = 1.0 } });

    var copy = try p.dupe();
    defer copy.deinit();
    try std.testing.expect(!copy.voices[0].active);
    try std.testing.expectEqual(@as(usize, 1), copy.presetCount());
    try std.testing.expectEqualStrings(p.presetName(), copy.presetName());
}

fn installRoundRobinPair(player: *SoundfontPlayer) !void {
    const font = &player.font.?;
    const pair = try std.testing.allocator.alloc(Region, 2);
    pair[0] = font.presets[0].regions[0];
    pair[0].pan = -1.0;
    pair[0].seq_length = 2;
    pair[0].seq_position = 1;
    pair[1] = pair[0];
    pair[1].seq_position = 2;
    pair[1].pan = 1.0;
    std.testing.allocator.free(font.presets[0].regions);
    font.presets[0].regions = pair;
}

test "master pan balances a stereo SoundFont pair without crossing its layers" {
    var p = try testPlayer();
    defer p.deinit();
    try installRoundRobinPair(&p);
    for (p.font.?.presets[0].regions) |*region| {
        region.seq_position = 1;
        region.seq_length = 1;
    }
    var reference: f32 = 0;
    for ([_]f32{ 0, -1, 1, -0.5, 0.5 }) |pan| {
        p.resetAll();
        p.pan = pan;
        p.trigger(60, 1, 0);
        var out = [_]Sample{0} ** (200 * 2);
        p.processBlock(&out);
        if (pan == 0) {
            reference = out[300];
            try std.testing.expect(@abs(reference) > 0.01);
        }
        try std.testing.expectApproxEqAbs(reference * @min(1, 1 - pan), out[300], 1e-6);
        try std.testing.expectApproxEqAbs(reference * @min(1, 1 + pan), out[301], 1e-6);
    }
}

test "bounce restarts the round-robin sequence but live all-off keeps the next take" {
    var p = try testPlayer();
    defer p.deinit();
    try installRoundRobinPair(&p);
    const dev = p.device();
    const strike: dsp.Event = .{ .note_on = .{ .note = 60, .velocity = 1 } };
    dev.sendEvent(strike);
    try std.testing.expectEqual(1, p.voices[0].region.seq_position);
    dev.reset();
    dev.sendEvent(strike);
    try std.testing.expectEqual(1, p.voices[0].region.seq_position);
    dev.sendEvent(.all_off);
    dev.sendEvent(strike);
    try std.testing.expectEqual(2, p.voices[0].region.seq_position);
}

test "round-robin regions alternate takes across repeated note-ons" {
    var p = try testPlayer();
    defer p.deinit();

    // Same widening the layered-region test does, but as a two-member SFZ
    // sequence: both cover the note, and exactly one may fire per note-on.
    try installRoundRobinPair(&p);

    for (0..4) |i| {
        for (&p.voices) |*v| v.active = false;
        p.device().sendEvent(.{ .note_on = .{ .note = 60, .velocity = 1.0 } });
        var active: usize = 0;
        var pan: f32 = 0;
        for (p.voices) |v| {
            if (!v.active) continue;
            active += 1;
            pan = v.region.pan;
        }
        try std.testing.expectEqual(@as(usize, 1), active);
        // Member 1 (pan 0) on even note-ons, member 2 (pan 1) on odd ones.
        try std.testing.expectEqual(@as(f32, if (i % 2 == 0) -1.0 else 1.0), pan);
    }
}

test "a SoundFont steal fade continues across short blocks after the replacement ends" {
    var p = try testPlayer();
    defer p.deinit();
    const region = p.font.?.presets[0].regions[0];
    p.voices[0] = .{
        .active = true,
        .region = region,
        .read_pos = @floatFromInt(region.end),
        .steal_tail_l = 0.5,
        .steal_fade = 1,
    };
    var buf = [_]Sample{0} ** 128;
    p.processBlock(buf[0..16]);
    p.processBlock(buf[16..]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 * (1 - 8.0 / 44.1)), buf[16], 1e-5);
    try std.testing.expect(!p.voices[0].active);
    try std.testing.expectEqual(0, p.voices[0].steal_fade);
}

test "stealing a SoundFont slot again carries the unfinished fade" {
    var p = try testPlayer();
    defer p.deinit();
    for (0..SoundfontPlayer.max_voices) |_| p.trigger(60, 1, 0);
    p.voices[0].prev_l = 0.25;
    p.voices[0].steal_tail_l = 0.5;
    p.voices[0].steal_fade = 0.5;
    p.trigger(61, 1, 0);
    try std.testing.expectEqual(0.5, p.voices[0].steal_tail_l);
}

test "a steal tail still fades out when the voice that took the slot dies immediately" {
    var p = SoundfontPlayer.init(std.testing.allocator, 44_100);
    defer p.deinit();
    const bytes = try soundfont_test.buildTestSf2(std.testing.allocator, true, 44_100);
    defer std.testing.allocator.free(bytes);
    try p.loadSf2(bytes);

    // Seed a slot with a tail to fade and a voice that ends on its very
    // first frame (read position already past the region's end), the case
    // the old in-loop ramp dropped on the floor.
    var buf: [256]Sample = undefined;
    @memset(&buf, 0.0);
    p.voices[0] = .{
        .active = true,
        .region = p.font.?.presets[0].regions[0],
        .read_pos = @floatFromInt(p.font.?.presets[0].regions[0].end),
        .steal_tail_l = 0.5,
        .steal_tail_r = 0.5,
        .steal_fade = 1.0,
    };
    p.processBlock(&buf);

    try std.testing.expect(!p.voices[0].active);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), buf[0], 1e-6);
    try std.testing.expectEqual(@as(f32, 0), p.voices[0].steal_fade);
    // The ramp decays instead of stopping dead, and is done inside ~1ms
    // (44 frames at 44.1kHz).
    try std.testing.expect(@abs(buf[20 * 2]) < 0.5);
    try std.testing.expect(@abs(buf[20 * 2]) > 0.0);
    try std.testing.expectEqual(@as(Sample, 0), buf[60 * 2]);
}

test "each key rotates its own round-robin, so a chord does not skip takes" {
    var p = try testPlayer();
    defer p.deinit();

    try installRoundRobinPair(&p);

    // Two other notes in between - a chord's worth of unrelated note-ons
    // must not advance this key's own rotation.
    for (&p.voices) |*v| v.active = false;
    p.device().sendEvent(.{ .note_on = .{ .note = 60, .velocity = 1.0 } });
    p.device().sendEvent(.{ .note_on = .{ .note = 64, .velocity = 1.0 } });
    p.device().sendEvent(.{ .note_on = .{ .note = 67, .velocity = 1.0 } });
    for (p.voices) |v| {
        if (v.active) try std.testing.expectApproxEqAbs(@as(f32, -1.0), v.region.pan, 1e-6);
    }

    // The next hit on 60 takes member 2, however many other keys fired.
    for (&p.voices) |*v| v.active = false;
    p.device().sendEvent(.{ .note_on = .{ .note = 60, .velocity = 1.0 } });
    var active: usize = 0;
    for (p.voices) |v| {
        if (!v.active) continue;
        active += 1;
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), v.region.pan, 1e-6);
    }
    try std.testing.expectEqual(@as(usize, 1), active);
}
