const std = @import("std");
const dsp = @import("dsp/device.zig");
const types = @import("core/types.zig");
const PolySynth = @import("dsp/synth.zig").PolySynth;
const Sampler = @import("dsp/sampler.zig").Sampler;
const DrumMachine = @import("dsp/drum_sampler.zig").DrumMachine;
const Slicer = @import("dsp/slicer.zig").Slicer;
const SoundfontPlayer = @import("dsp/soundfont_player.zig").SoundfontPlayer;
const Compressor = @import("dsp/compressor.zig").Compressor;
const MultibandComp = @import("dsp/multiband_comp.zig").MultibandComp;
const Ott = @import("dsp/ott.zig").Ott;
const StereoDelay = @import("dsp/delay.zig").StereoDelay;
const Reverb = @import("dsp/reverb.zig").Reverb;
const eq_mod = @import("dsp/eq.zig");
const ParametricEq = eq_mod.ParametricEq;
const Gate = @import("dsp/gate.zig").Gate;
const Saturator = @import("dsp/saturator.zig").Saturator;
const Amp = @import("dsp/amp.zig").Amp;
const Crusher = @import("dsp/crusher.zig").Crusher;
const Chorus = @import("dsp/chorus.zig").Chorus;
const Phaser = @import("dsp/phaser.zig").Phaser;
const Flanger = @import("dsp/flanger.zig").Flanger;
const Tape = @import("dsp/tape.zig").Tape;
const FreqShifter = @import("dsp/freq_shift.zig").FreqShifter;
const PitchShift = @import("dsp/pitch_shift.zig").PitchShift;
const Filter = @import("dsp/filter.zig").Filter;
const Limiter = @import("dsp/limiter.zig").Limiter;
const Utility = @import("dsp/utility.zig").Utility;
const StereoWidth = @import("dsp/stereo_width.zig").StereoWidth;
const AutoPan = @import("dsp/auto_pan.zig").AutoPan;
const TransientShaper = @import("dsp/transient_shaper.zig").TransientShaper;
const Expander = @import("dsp/expander.zig").Expander;
const Clipper = @import("dsp/clipper.zig").Clipper;
const CrossoverFx = @import("dsp/crossover_fx.zig").CrossoverFx;
pub const ClapPlugin = @import("clap/plugin.zig").ClapPlugin;
pub const Vst3Plugin = @import("vst3/plugin.zig").Vst3Plugin;
const PatternPlayer = @import("dsp/pattern.zig").PatternPlayer;
const Transport = @import("transport.zig").Transport;
const FxModBus = @import("dsp/fx_mod.zig").Bus;
const fx_params = @import("dsp/fx_params.zig");

/// A signal source: generates audio from MIDI events.
/// Add new synthesiser/sampler variants here as the engine grows.
/// `empty` is a track with no instrument inserted yet - it produces no
/// device, so `chain()` omits it and the engine renders the track silent.
pub const Instrument = union(enum) {
    empty,
    /// A track whose sound is its clips, not a generator. The arrangement
    /// renders its audio regions straight into the track scratch (see
    /// `Engine.renderOneTrack`), so like `empty` this produces no device and
    /// `chain()` omits it - the FX rack, sends and automation still apply.
    /// It exists so arming, the picker and the status line can name what a
    /// recording track is instead of a Sampler standing in for one.
    audio,
    poly_synth: PolySynth,
    /// Single-clip chromatic sampler. Owns its clip; deinit frees it.
    sampler: Sampler,
    /// DrumMachine stores its own allocator; deinit() needs no external one.
    /// The DrumMachine's internal `transport` pointer stays valid because the
    /// engine (and therefore its Transport) is heap-allocated.
    drum_machine: DrumMachine,
    /// Step-sequenced sample chopper - one shared clip cut into
    /// independently-triggerable slices. Same `*const Transport` stability
    /// rule as `drum_machine`.
    slicer: Slicer,
    clap: *ClapPlugin,
    vst3: *Vst3Plugin,
    /// SoundFont (.sf2) multi-timbral player - a preset picked from a
    /// loaded font, played chromatically like `poly_synth`/`sampler`.
    soundfont: SoundfontPlayer,
    /// Bundled acoustic sample banks (dsp/builtin_library.zig's SFZ
    /// catalog). Same player as `soundfont` - only the content source and
    /// therefore the browsing UI differ: `acoustic` picks a bundled patch,
    /// `soundfont` loads a user .sf2. Everything downstream (melodic
    /// pattern, params, persistence shape) treats the two identically.
    acoustic: SoundfontPlayer,

    /// Returns a dsp.Device fat-pointer whose `.ptr` is stable as long as
    /// the parent Rack (heap-allocated) is alive, or null for `empty`.
    pub fn device(self: *Instrument) ?dsp.Device {
        return switch (self.*) {
            .empty, .audio => null,
            .clap => |plugin| plugin.device(),
            .vst3 => |plugin| plugin.device(),
            inline else => |*p| p.device(),
        };
    }

    pub fn deinit(self: *Instrument) void {
        switch (self.*) {
            .empty, .audio => {},
            .clap => |plugin| plugin.deinit(),
            .vst3 => |plugin| plugin.deinit(),
            inline else => |*p| p.deinit(),
        }
    }

    pub fn automatableParams(self: *const Instrument) []const dsp.AutomatableParam {
        return switch (self.*) {
            .poly_synth => &PolySynth.automatable_params,
            .sampler => &Sampler.automatable_params,
            .soundfont, .acoustic => &SoundfontPlayer.automatable_params,
            .clap => |plugin| plugin.automationParams(),
            .vst3 => |plugin| plugin.automationParams(),
            .drum_machine, .slicer, .empty, .audio => &.{},
        };
    }
};

/// The instrument variants, as a plain enum - used by the instrument picker
/// and `Session.setInstrument` to name a kind without a payload.
pub const InstrumentKind = std.meta.Tag(Instrument);

/// Per-frame step of the bypass crossfade (see `FxUnit.wet`): a ~5ms fade at
/// 48kHz, the same length LSP's Bypass class defaults to. Fixed rather than
/// derived from the session rate because an FxUnit is rate-agnostic and the
/// exact fade length does not matter - only that it is not instant.
const bypass_fade_step: f32 = 1.0 / 240.0;

/// Frames of dry signal the crossfade copies at a time. Only reached while a
/// fade is in flight.
const fade_chunk_frames: usize = 128;

/// One effect processor a chain slot can hold. Add new unit variants here as
/// the engine grows - the TUI's picker and persistence key off `FxKind`.
/// chorus/pitch_shift/delay/reverb own heap buffers (mod/delay/grain lines);
/// deinit frees them.
pub const FxPayload = union(enum) {
    gate: Gate,
    comp: Compressor,
    sidechain: Compressor,
    mb_comp: MultibandComp,
    ott: Ott,
    limiter: Limiter,
    expander: Expander,
    clipper: Clipper,
    crossover: CrossoverFx,
    transient_shaper: TransientShaper,
    eq: ParametricEq,
    filter: Filter,
    utility: Utility,
    stereo_width: StereoWidth,
    auto_pan: AutoPan,
    sat: Saturator,
    amp: Amp,
    crush: Crusher,
    chorus: Chorus,
    phaser: Phaser,
    flanger: Flanger,
    tape: Tape,
    freq_shift: FreqShifter,
    pitch_shift: PitchShift,
    delay: StereoDelay,
    reverb: Reverb,
    clap: *ClapPlugin,
    vst3: *Vst3Plugin,

    /// Returns a dsp.Device fat-pointer whose `.ptr` is stable as long as
    /// the parent FxUnit (heap-allocated by Fx.insert) is alive.
    pub fn device(self: *FxPayload) dsp.Device {
        return switch (self.*) {
            .clap => |plugin| plugin.device(),
            .vst3 => |plugin| plugin.device(),
            inline else => |*p| p.device(),
        };
    }

    pub fn deinit(self: *FxPayload, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .clap => |plugin| plugin.deinit(),
            .vst3 => |plugin| plugin.deinit(),
            .chorus => |*c| c.deinit(allocator),
            .flanger => |*f| f.deinit(allocator),
            .pitch_shift => |*p| p.deinit(allocator),
            .delay => |*d| d.deinit(allocator),
            .reverb => |*r| r.deinit(allocator),
            .limiter => |*l| l.deinit(allocator),
            .utility => |*u| u.deinit(allocator),
            else => {},
        }
    }

    /// Match save/load: keep the settings without carrying input audio
    /// or borrowed detector buffers into another chain.
    pub fn dupe(self: *const FxPayload, allocator: std.mem.Allocator, sr: u32) !FxPayload {
        switch (self.*) {
            .chorus => |c| {
                var nc = try Chorus.init(allocator, sr);
                nc.rate_hz = c.rate_hz;
                nc.depth_ms = c.depth_ms;
                nc.mix = c.mix;
                return .{ .chorus = nc };
            },
            .flanger => |f| {
                var nf = try Flanger.init(allocator, sr);
                nf.rate_hz = f.rate_hz;
                nf.depth = f.depth;
                nf.feedback = f.feedback;
                nf.mix = f.mix;
                return .{ .flanger = nf };
            },
            .pitch_shift => |p| {
                var np = try PitchShift.init(allocator, sr);
                np.semitones = p.semitones;
                np.cents = p.cents;
                np.formant = p.formant;
                np.mix = p.mix;
                return .{ .pitch_shift = np };
            },
            .delay => |d| {
                var nd = try StereoDelay.init(allocator, sr, 2.0);
                nd.time_s = d.time_s;
                nd.feedback = d.feedback;
                nd.mix = d.mix;
                nd.damp = d.damp;
                return .{ .delay = nd };
            },
            .reverb => |r| {
                var nr = try Reverb.init(allocator, sr);
                nr.mix = r.mix;
                nr.room = r.room;
                nr.damp = r.damp;
                nr.predelay_ms = r.predelay_ms;
                nr.width = r.width;
                nr.low_cut_hz = r.low_cut_hz;
                nr.impulse = r.impulse;
                return .{ .reverb = nr };
            },
            .limiter => |l| {
                var nl = try Limiter.init(allocator, sr);
                nl.ceiling = l.ceiling;
                nl.release_ms = l.release_ms;
                nl.lookahead_ms = l.lookahead_ms;
                nl.true_peak = l.true_peak;
                nl.alr = l.alr;
                nl.alr_knee_db = l.alr_knee_db;
                nl.alr_release_ms = l.alr_release_ms;
                return .{ .limiter = nl };
            },
            .utility => |u| {
                var nu = try Utility.init(allocator, sr);
                nu.gain_db = u.gain_db;
                nu.invert = u.invert;
                nu.mono = u.mono;
                nu.mono_below_hz = u.mono_below_hz;
                nu.channel = u.channel;
                nu.swap = u.swap;
                nu.delay_frames = u.delay_frames;
                nu.noise_on = u.noise_on;
                nu.noise_color = u.noise_color;
                nu.noise_db = u.noise_db;
                nu.autogain_on = u.autogain_on;
                nu.autogain_target_lufs = u.autogain_target_lufs;
                return .{ .utility = nu };
            },
            .clap => |plugin| {
                const copy = try ClapPlugin.load(allocator, plugin.pluginPath(), plugin.id(), sr);
                errdefer copy.deinit();
                if (plugin.transport) |transport| copy.attachTransport(transport);
                if (try plugin.saveState(allocator)) |state| {
                    defer allocator.free(state);
                    _ = try copy.loadState(state);
                }
                return .{ .clap = copy };
            },
            .vst3 => |plugin| {
                const copy = try Vst3Plugin.load(allocator, plugin.pluginPath(), plugin.classId(), sr, false);
                errdefer copy.deinit();
                if (plugin.transport) |transport| copy.attachTransport(transport);
                const component = try plugin.saveComponentState(allocator);
                defer allocator.free(component);
                const controller = try plugin.saveControllerState(allocator);
                defer if (controller) |c| allocator.free(c);
                try copy.loadState(component, controller orelse &.{});
                return .{ .vst3 = copy };
            },
            inline else => |value, tag| {
                var copy = value;
                copy.reset();
                if (tag == .auto_pan) copy.transport = null;
                // Reset clears history but keeps the original filter design.
                // Presets and pasted units can cross project sample rates.
                switch (tag) {
                    .eq => {
                        copy.sr = @floatFromInt(@max(sr, 1));
                        copy.setAnalog(copy.analog);
                    },
                    .mb_comp, .crossover => {
                        copy.sample_rate = @floatFromInt(@max(sr, 1));
                        copy.setXovers(copy.xover_lo_hz, copy.xover_hi_hz);
                    },
                    .ott => {
                        copy.mb.sample_rate = @floatFromInt(@max(sr, 1));
                        copy.mb.setXovers(copy.mb.xover_lo_hz, copy.mb.xover_hi_hz);
                    },
                    .sat => copy.dc_pole = Saturator.init(sr).dc_pole,
                    .stereo_width, .crush => {},
                    else => copy.sample_rate = @TypeOf(copy).init(sr).sample_rate,
                }
                return @unionInit(FxPayload, @tagName(tag), copy);
            },
        }
    }
};

/// The effect variants as a plain enum - names a kind without a payload,
/// same role InstrumentKind plays for instruments.
pub const FxKind = std.meta.Tag(FxPayload);

/// One inserted chain slot. Heap-allocated by `Fx.insert` so the device
/// pointer the engine holds stays stable across chain edits (insert, remove,
/// reorder only shuffle the pointer list, never move the unit itself).
pub const FxUnit = struct {
    payload: FxPayload,
    /// Stable across reorder/save/load. Matrix routes target this, not slot.
    instance_id: u32,
    /// Bypassed units stay in `chain()` and fade out instead of vanishing
    /// from it - see `wet`.
    bypassed: bool = false,
    /// Crossfade position between the unit's output (1) and its untouched
    /// input (0). Flipping `bypassed` used to drop the unit out of the
    /// device list between blocks, which steps the signal at the splice:
    /// audible as a click on anything with a tail, a filter, or any gain
    /// at all. This ramps instead, at `bypass_fade_step` per frame.
    ///
    /// Once the fade has settled at 0 the unit stops processing entirely,
    /// so a bypassed chain still costs nothing and still passes audio
    /// through bit for bit. Clear built-in tails once the fade is inaudible
    /// so they cannot resume minutes later on the way back in.
    wet: f32 = 1.0,
    mod_bus: ?*const FxModBus = null,
    /// Two automation lanes at one sample arrive as separate events.
    /// Keep the first request before its single-knob clamp until audio runs.
    pending_xover: ?struct { low: bool, value: f32 } = null,

    pub fn kind(self: *const FxUnit) FxKind {
        return std.meta.activeTag(self.payload);
    }

    /// Bypass with no fade, for the paths where there is nothing to fade
    /// from: loading a project, duplicating a chain, building a fixture.
    /// The live toggle sets `bypassed` on its own and lets `processBlock`
    /// ramp `wet` across.
    pub fn setBypassed(self: *FxUnit, on: bool) void {
        self.bypassed = on;
        self.wet = if (on) 0.0 else 1.0;
    }

    fn mod(self: *const FxUnit, param_id: u16) f32 {
        return if (self.mod_bus) |bus| bus.amount(self.instance_id, param_id) else 0.0;
    }

    /// Runs the payload, crossfading against the dry input while `wet` is
    /// travelling between bypassed and active. A settled bypass returns
    /// without touching the buffer or the payload at all.
    fn processBlock(self: *FxUnit, buf: []types.Sample, frame_offset: u32) void {
        self.pending_xover = null;
        const target: f32 = if (self.bypassed) 0.0 else 1.0;
        if (!std.math.isFinite(self.wet)) self.wet = target;
        if (self.wet == target) {
            if (target == 0.0) {
                if (self.payload == .sidechain) self.payload.sidechain.reset();
                return;
            }
            self.withModulation(.render, buf, frame_offset);
            return;
        }
        // Fading: keep a dry copy to blend against. Chunked so the copy is
        // a small stack buffer rather than a per-unit allocation the size
        // of the largest block the engine can hand out - the fade only
        // lasts a few milliseconds, so the chunking never costs anything
        // in the steady state.
        // Each process call consumes its detector, so slice it with the audio.
        const detector = if (self.payload == .sidechain) self.payload.sidechain.detector else null;
        var chunk: [fade_chunk_frames * 2]types.Sample = undefined;
        var off: usize = 0;
        while (off < buf.len) {
            const len = @min(buf.len - off, chunk.len);
            const slice = buf[off..][0..len];
            @memcpy(chunk[0..len], slice);
            if (detector) |d| {
                self.payload.sidechain.detector = if (d.len == buf.len) d[off..][0..len] else null;
            }
            self.withModulation(.render, slice, frame_offset +| @as(u32, @intCast(off / 2)));
            var f: usize = 0;
            while (f + 1 < len) : (f += 2) {
                self.wet = if (target > self.wet)
                    @min(target, self.wet + bypass_fade_step)
                else
                    @max(target, self.wet - bypass_fade_step);
                slice[f] = chunk[f] * (1.0 - self.wet) + slice[f] * self.wet;
                slice[f + 1] = chunk[f + 1] * (1.0 - self.wet) + slice[f + 1] * self.wet;
            }
            off += len;
            if (self.wet == 0.0 and self.payload != .clap and self.payload != .vst3) {
                self.reset();
                return;
            }
        }
    }

    /// Delay compensation must see the same effective knobs as rendering.
    /// Both calls run on the audio thread and restore the saved controls.
    fn withModulation(self: *FxUnit, comptime action: enum { render, latency }, buf: []types.Sample, frame_offset: u32) if (action == .render) void else u32 {
        const max_params = 256;
        var modded_idx: [max_params]u16 = undefined;
        var modded_base: [max_params]f32 = undefined;
        var modded_count: usize = 0;
        var paired_low: ?f32 = null;
        // An EQ kind changes which knob shares the gain/slope row and can
        // turn dynamics off. Solo also changes the other bands' switches.
        var eq_base: [eq_mod.num_eq_bands]struct { gain: f32, slope: u8, dyn: bool, solo: bool } = undefined;
        const count = if (self.mod_bus != null and self.mod_bus.?.count != 0) fx_params.paramCount(self.kind()) else 0;
        std.debug.assert(count <= max_params);
        for (0..count) |idx| {
            if (!fx_params.isAutomatable(self.kind(), idx)) continue;
            const amount = self.mod(@intCast(idx));
            if (amount == 0.0) continue;
            if (modded_count == 0 and self.payload == .eq) {
                for (&eq_base, &self.payload.eq.bands) |*base, *b| {
                    base.* = .{ .gain = b.gain_db, .slope = b.slope, .dyn = b.dyn_enabled, .solo = b.solo };
                }
            }
            const range = fx_params.paramRange(&self.payload, idx);
            modded_idx[modded_count] = @intCast(idx);
            modded_base[modded_count] = fx_params.getParam(&self.payload, idx);
            const value = modded_base[modded_count] + amount * (range[1] - range[0]);
            modded_count += 1;
            // A simultaneous sweep can move the lower point past the
            // previous upper point. Only single-knob moves clamp against it.
            if (self.payload == .crossover or self.payload == .mb_comp) {
                if (idx == fx_params.mb_xover_lo and self.mod(fx_params.mb_xover_hi) != 0) {
                    paired_low = value;
                    continue;
                }
                if (idx == fx_params.mb_xover_hi and paired_low != null) {
                    self.setXovers(paired_low.?, value);
                    continue;
                }
            }
            fx_params.setParamAbsolute(&self.payload, idx, value);
        }

        const payload = self.payload.device();
        const result = if (action == .latency) payload.latencyFrames() else payload.processAt(buf, frame_offset);

        // Twice, because a setter can clamp against a sibling field that is
        // still holding *its* modulated value on the first pass - the same
        // stale-sibling trap `MultibandComp.setXovers` exists to dodge on
        // load. Only one of a mutually-clamped pair can be blocked at a
        // time (each setter's other bound is a fixed constant), so the
        // second pass always lands both. A no-op for every param whose
        // setter clamps against nothing.
        for (0..2) |_| {
            for (modded_idx[0..modded_count], modded_base[0..modded_count]) |idx, base|
                fx_params.setParamAbsolute(&self.payload, idx, base);
        }
        if (modded_count != 0 and self.payload == .eq) {
            const eq = &self.payload.eq;
            for (eq_base, &eq.bands, 0..) |base, *b, i| {
                if (b.slope != base.slope) eq.setType(i, b.kind, base.slope);
                if (b.gain_db != base.gain) eq.setGain(i, base.gain);
                if (b.dyn_enabled != base.dyn) eq.setDynEnabled(i, base.dyn);
                b.solo = base.solo;
            }
        }
        return result;
    }

    fn setXovers(self: *FxUnit, low: f32, high: f32) void {
        switch (self.payload) {
            inline .crossover, .mb_comp => |*unit| unit.setXovers(low, high),
            else => unreachable,
        }
    }

    fn reset(self: *FxUnit) void {
        self.pending_xover = null;
        self.setBypassed(self.bypassed);
        self.payload.device().reset();
    }

    fn latencyTarget(self: *const FxUnit) ?u32 {
        return switch (self.payload) {
            .pitch_shift, .limiter, .sat, .tape => self.instance_id,
            else => null,
        };
    }

    fn latencyFrames(self: *FxUnit) u32 {
        // A settled bypass is a wire: it neither delays nor processes, so
        // it must not claim the payload's latency and have the engine
        // compensate for a unit that is not running.
        if (self.bypassed and self.wet == 0.0) return 0;
        if (self.mod_bus != null and self.mod_bus.?.count != 0 and self.latencyTarget() != null)
            return self.withModulation(.latency, &.{}, 0);
        return self.payload.device().latencyFrames();
    }

    /// A unit is a transparent wrapper around its payload, so it must pass
    /// events through the same way it passes `process`/`reset`/latency
    /// through. Leaving `.event` off the vtable made `Device.sendEvent` a
    /// silent no-op for every FX unit on every track, group, and master
    /// chain - which killed sidechain compression outright, since
    /// `Engine.processChainWithSidechain` hands a compressor its detector
    /// buffer through exactly this path and the comp then fell back to
    /// self-detection (audible as flat attenuation instead of pumping).
    ///
    /// An `automation_param` addressed to THIS unit's `instance_id` (see the
    /// event's own doc comment) is handled here directly instead of being
    /// forwarded - no individual FX kind implements `handleEvent` for it,
    /// unlike instruments, since a plain effect has no note/CC concept to
    /// hang a dispatch method off of. `isAutomatable` guards against a
    /// stale/out-of-range index (e.g. a comp sidechain row, never a legal
    /// automation target) reaching a live field write.
    fn handleEvent(self: *FxUnit, ev: dsp.Event) void {
        switch (ev) {
            .automation_param => |p| {
                if (p.instance_id == 0 or p.instance_id != self.instance_id) return;
                const idx: usize = @intCast(p.id);
                if (!fx_params.isPayloadAutomatable(&self.payload, idx)) return;
                if ((self.payload == .crossover or self.payload == .mb_comp) and
                    (idx == fx_params.mb_xover_lo or idx == fx_params.mb_xover_hi))
                {
                    if (!std.math.isFinite(p.value)) return;
                    const low = idx == fx_params.mb_xover_lo;
                    if (self.pending_xover) |other| {
                        if (other.low != low) {
                            self.setXovers(if (low) p.value else other.value, if (low) other.value else p.value);
                            self.pending_xover = null;
                            return;
                        }
                    }
                    self.pending_xover = .{ .low = low, .value = p.value };
                }
                switch (self.payload) {
                    .clap => |plugin| {
                        const info = plugin.parameterInfo(@intCast(idx)) orelse return;
                        plugin.setParameterAt(info.id, info.cookie, p.value, p.sample_offset);
                    },
                    .vst3 => |plugin| {
                        const info = plugin.parameterInfo(idx) orelse return;
                        plugin.setParameterAt(info.id, p.value, p.sample_offset);
                    },
                    else => fx_params.setParamAbsolute(&self.payload, idx, p.value),
                }
            },
            else => self.payload.device().sendEvent(ev),
        }
    }

    const vtable: dsp.Device.VTable = .{
        .latency_target = struct {
            fn call(ptr: *anyopaque) ?u32 {
                const self: *FxUnit = @ptrCast(@alignCast(ptr));
                return self.latencyTarget();
            }
        }.call,
        .sample_offset_events = struct {
            fn call(ptr: *anyopaque) bool {
                const self: *FxUnit = @ptrCast(@alignCast(ptr));
                return self.payload.device().acceptsSampleOffsetEvents();
            }
        }.call,
        .event = struct {
            fn call(ptr: *anyopaque, ev: dsp.Event) void {
                const self: *FxUnit = @ptrCast(@alignCast(ptr));
                self.handleEvent(ev);
            }
        }.call,
        .process = struct {
            fn call(ptr: *anyopaque, buf: []types.Sample) void {
                const self: *FxUnit = @ptrCast(@alignCast(ptr));
                self.processBlock(buf, 0);
            }
        }.call,
        .process_at = struct {
            fn call(ptr: *anyopaque, buf: []types.Sample, frame_offset: u32) void {
                const self: *FxUnit = @ptrCast(@alignCast(ptr));
                self.processBlock(buf, frame_offset);
            }
        }.call,
        .reset = struct {
            fn call(ptr: *anyopaque) void {
                const self: *FxUnit = @ptrCast(@alignCast(ptr));
                self.reset();
            }
        }.call,
        .latency_frames = struct {
            fn call(ptr: *anyopaque) u32 {
                const self: *FxUnit = @ptrCast(@alignCast(ptr));
                return self.latencyFrames();
            }
        }.call,
    };

    pub fn device(self: *FxUnit) dsp.Device {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

/// User-built effect chain: an ordered list of inserted units, applied in
/// series after the instrument. Starts empty; the user inserts units where
/// they want them (duplicates allowed), reorders, bypasses, and removes.
/// Shared by every track's Rack and the engine's master bus
/// (Session.master_fx) - the same units plug into either one the same way.
pub const Fx = struct {
    units: std.ArrayListUnmanaged(*FxUnit) = .empty,
    next_instance_id: u32 = 1,

    /// Chain length cap. Every unit costs a stack slot in the fixed-size
    /// `[max_units]Device` buffers the audio thread builds each block, so it
    /// stays a compile-time bound rather than growing freely. It has to be at
    /// least the internal kind count, since `internal_fx_kinds` builds a chain
    /// holding one of each; 32 leaves room for the next few units on top of
    /// that, and is well past any musically useful insert count.
    pub const max_units = 32;

    fn allocInstanceId(self: *Fx) u32 {
        while (true) {
            const id = self.next_instance_id;
            self.next_instance_id +%= 1;
            if (self.next_instance_id == 0) self.next_instance_id = 1;
            if (id == 0) continue;
            var used = false;
            for (self.units.items) |u| {
                if (u.instance_id == id) {
                    used = true;
                    break;
                }
            }
            if (!used) return id;
        }
    }

    pub fn findInstance(self: *const Fx, id: u32) ?*FxUnit {
        for (self.units.items) |u| if (u.instance_id == id) return u;
        return null;
    }

    pub fn attachTransport(self: *Fx, transport: *const Transport) void {
        for (self.units.items) |unit| switch (unit.payload) {
            .auto_pan => |*effect| effect.attachTransport(transport),
            inline .clap, .vst3 => |plugin| if (plugin.transport != transport) plugin.attachTransport(transport),
            else => {},
        };
    }

    /// New inserts and the editor's reset action share the same levels.
    pub fn initPayload(allocator: std.mem.Allocator, kind: FxKind, sr: u32) !FxPayload {
        var payload = try basePayload(allocator, kind, sr);
        setInsertLevels(&payload);
        return payload;
    }

    fn setInsertLevels(payload: *FxPayload) void {
        switch (payload.*) {
            .amp => |*amp| {
                amp.drive_db = 0;
                amp.master_db = 0;
                amp.out_db = -6;
            },
            .sat => |*sat| {
                sat.drive_db = 6;
                sat.out_db = -6;
            },
            .auto_pan => |*pan| pan.depth = 0.4,
            inline .chorus, .phaser, .flanger, .reverb => |*effect| effect.mix = 0.2,
            else => {},
        }
    }

    fn basePayload(allocator: std.mem.Allocator, kind: FxKind, sr: u32) !FxPayload {
        // zig fmt: off
        return switch (kind) {
            .gate    => .{ .gate = Gate.init(sr) },
            .comp    => .{ .comp = Compressor.init(sr) },
            .sidechain => .{ .sidechain = Compressor.initSidechain(sr) },
            .mb_comp => .{ .mb_comp = MultibandComp.init(sr) },
            .ott     => blk: {
                var ott = Ott.init(sr);
                ott.setDepth(0.1);
                break :blk .{ .ott = ott };
            },
            .eq      => .{ .eq = ParametricEq.init(sr) },
            .filter  => .{ .filter = Filter.init(sr) },
            .utility => .{ .utility = try Utility.init(allocator, sr) },
            .stereo_width => .{ .stereo_width = .{} },
            .auto_pan => .{ .auto_pan = AutoPan.init(sr) },
            .transient_shaper => .{ .transient_shaper = TransientShaper.init(sr) },
            .limiter => .{ .limiter = try Limiter.init(allocator, sr) },
            .expander => .{ .expander = Expander.init(sr) },
            .clipper => .{ .clipper = Clipper.init(sr) },
            .crossover => .{ .crossover = CrossoverFx.init(sr) },
            .sat     => .{ .sat = Saturator.init(sr) },
            .amp     => .{ .amp = Amp.init(sr) },
            .crush   => .{ .crush = .{} },
            .chorus  => .{ .chorus = try Chorus.init(allocator, sr) },
            .phaser  => .{ .phaser = Phaser.init(sr) },
            .flanger => .{ .flanger = try Flanger.init(allocator, sr) },
            .tape    => .{ .tape = Tape.init(sr) },
            .freq_shift => .{ .freq_shift = FreqShifter.init(sr) },
            .pitch_shift => .{ .pitch_shift = try PitchShift.init(allocator, sr) },
            .delay   => blk: {
                var delay = try StereoDelay.init(allocator, sr, 2.0);
                delay.time_s = 0.25;
                break :blk .{ .delay = delay };
            },
            .reverb  => .{ .reverb = try Reverb.init(allocator, sr) },
            .clap    => return error.ClapPluginRequiresPath,
            .vst3    => return error.Vst3PluginRequiresPath,
            // zig fmt: on
        };
    }

    /// Insert a fresh `kind` unit (defaults) at `pos`, clamped to the chain
    /// end. Fails without touching the chain on `error.ChainFull` / OOM.
    pub fn insert(self: *Fx, allocator: std.mem.Allocator, pos: usize, kind: FxKind, sr: u32) !*FxUnit {
        const unit = try self.insertStored(allocator, pos, kind, sr);
        setInsertLevels(&unit.payload);
        return unit;
    }

    /// Presets and saved chains can omit knobs. Keep the values they were authored with.
    pub fn insertStored(self: *Fx, allocator: std.mem.Allocator, pos: usize, kind: FxKind, sr: u32) !*FxUnit {
        if (self.units.items.len >= max_units) return error.ChainFull;
        const unit = try allocator.create(FxUnit);
        errdefer allocator.destroy(unit);
        unit.* = .{ .payload = try basePayload(allocator, kind, sr), .instance_id = self.allocInstanceId() };
        errdefer unit.payload.deinit(allocator);
        try self.units.insert(allocator, @min(pos, self.units.items.len), unit);
        return unit;
    }

    /// Insert a settings-only copy with a fresh instance id.
    pub fn insertDupe(self: *Fx, allocator: std.mem.Allocator, pos: usize, source: *const FxUnit, sr: u32) !*FxUnit {
        if (self.units.items.len >= max_units) return error.ChainFull;
        const unit = try allocator.create(FxUnit);
        errdefer allocator.destroy(unit);
        unit.* = .{ .payload = try source.payload.dupe(allocator, sr), .instance_id = self.allocInstanceId() };
        errdefer unit.payload.deinit(allocator);
        unit.setBypassed(source.bypassed);
        try self.units.insert(allocator, @min(pos, self.units.items.len), unit);
        return unit;
    }

    pub fn insertClap(
        self: *Fx,
        allocator: std.mem.Allocator,
        pos: usize,
        path: []const u8,
        plugin_id: []const u8,
        sr: u32,
    ) !*FxUnit {
        if (self.units.items.len >= max_units) return error.ChainFull;
        const plugin = try ClapPlugin.load(allocator, path, plugin_id, sr);
        errdefer plugin.deinit();
        // An effect needs somewhere to receive the chain's audio; how many
        // ports it has beyond that is its own business (mixers and
        // sidechain effects declare several, and demanding exactly one
        // locked all of them out).
        if (plugin.audio_inputs_count == 0) return error.ClapPluginIsNotEffect;
        const unit = try allocator.create(FxUnit);
        errdefer allocator.destroy(unit);
        unit.* = .{ .payload = .{ .clap = plugin }, .instance_id = self.allocInstanceId() };
        try self.units.insert(allocator, @min(pos, self.units.items.len), unit);
        return unit;
    }

    pub fn insertVst3(self: *Fx, allocator: std.mem.Allocator, pos: usize, path: []const u8, plugin_id: []const u8, sr: u32) !*FxUnit {
        if (self.units.items.len >= max_units) return error.ChainFull;
        const plugin = try Vst3Plugin.load(allocator, path, plugin_id, sr, false);
        errdefer plugin.deinit();
        const unit = try allocator.create(FxUnit);
        errdefer allocator.destroy(unit);
        unit.* = .{ .payload = .{ .vst3 = plugin }, .instance_id = self.allocInstanceId() };
        try self.units.insert(allocator, @min(pos, self.units.items.len), unit);
        return unit;
    }

    /// Remove and free the unit at `idx`. Push the new chain to the engine
    /// (setTrackChain/syncMasterChain) in the same control-thread breath.
    pub fn remove(self: *Fx, allocator: std.mem.Allocator, idx: usize) void {
        if (idx >= self.units.items.len) return;
        const unit = self.units.orderedRemove(idx);
        unit.payload.deinit(allocator);
        allocator.destroy(unit);
    }

    /// Swap two slots' positions. Unit memory never moves, so the engine's
    /// device pointers stay valid; re-sync the chain to apply the new order.
    pub fn swap(self: *Fx, a: usize, b: usize) void {
        if (a == b or a >= self.units.items.len or b >= self.units.items.len) return;
        std.mem.swap(*FxUnit, &self.units.items[a], &self.units.items[b]);
    }

    /// First unit of `kind` in chain order, or null.
    pub fn find(self: *const Fx, kind: FxKind) ?*FxUnit {
        const i = self.findIdx(kind) orelse return null;
        return self.units.items[i];
    }

    /// Index of the first unit of `kind`, or null.
    pub fn findIdx(self: *const Fx, kind: FxKind) ?usize {
        for (self.units.items, 0..) |u, i| if (u.kind() == kind) return i;
        return null;
    }

    pub fn deinit(self: *Fx, allocator: std.mem.Allocator) void {
        for (self.units.items) |u| {
            u.payload.deinit(allocator);
            allocator.destroy(u);
        }
        self.units.deinit(allocator);
    }

    /// Fills `buf` with every unit in chain order and returns the used
    /// slice. Bypassed units stay in the list: bypass is a crossfade the
    /// unit performs on itself (`FxUnit.wet`), and a unit dropped from the
    /// device list has no way to finish one. A settled bypass costs a
    /// predicted branch and returns the buffer untouched.
    pub fn chain(self: *Fx, buf: *[max_units]dsp.Device) []const dsp.Device {
        var len: usize = 0;
        for (self.units.items) |u| {
            buf[len] = u.device();
            len += 1;
        }
        return buf[0..len];
    }

    pub fn clearGroupSidechains(self: *Fx, gone: u8) void {
        for (self.units.items) |u| switch (u.payload) {
            .sidechain => |*c| if (c.sidechain_source) |sc| {
                if (sc.is_group and sc.track == gone) c.sidechain_source = null;
            },
            else => {},
        };
    }

    /// Sidechain-detector source per chain slot, parallel to `chain()`'s own
    /// device ordering (same units, same order, so the two always line up).
    /// Only `.sidechain` payloads with `sidechain_source` set produce a non-null
    /// entry; every other unit kind has no such concept. Feeds `Engine.
    /// set*SidechainSources` - see `Session`'s chain-sync call sites, which
    /// call this alongside `chain()` any time the chain (re)syncs.
    pub fn sidechainSources(self: *const Fx, buf: *[max_units]?Compressor.SidechainSource) []const ?Compressor.SidechainSource {
        var len: usize = 0;
        for (self.units.items) |u| {
            buf[len] = switch (u.payload) {
                .sidechain => |c| c.sidechain_source,
                else => null,
            };
            len += 1;
        }
        return buf[0..len];
    }

    /// Deep-copies the whole chain in order: fresh heap allocations for
    /// every owned buffer (delay/reverb lines, chorus mod line) so the copy
    /// shares no memory with the original and can be torn down
    /// independently. FX buffer *contents* (reverb tail, delay line) aren't
    /// preserved, only params - same as project save/load and `Rack.dupe`,
    /// which calls this for its own fx field.
    pub fn dupe(self: *const Fx, allocator: std.mem.Allocator, sr: u32) !Fx {
        var out: Fx = .{};
        errdefer out.deinit(allocator);
        for (self.units.items) |u| {
            const nu = try allocator.create(FxUnit);
            errdefer allocator.destroy(nu);
            nu.* = .{
                .payload = try u.payload.dupe(allocator, sr),
                .instance_id = u.instance_id,
            };
            nu.setBypassed(u.bypassed);
            errdefer nu.payload.deinit(allocator);
            try out.units.append(allocator, nu);
        }
        out.next_instance_id = self.next_instance_id;
        return out;
    }
};

pub const Rack = struct {
    instrument: Instrument,
    fx: Fx = .{},
    label: []const u8,
    /// Serialized pre-freeze project state. Empty for ordinary and flattened
    /// racks; frozen audio keeps bytes, never live instrument/plugin objects.
    frozen_state: []u8 = &.{},
    frozen_track: u16 = 0,
    /// Rendered from pattern mode, so its audio region repeats while song
    /// mode is off. Applies to frozen and permanently flattened tracks.
    rendered_loop: bool = false,
    /// True when `label` was heap-allocated (e.g. loaded from a project file)
    /// and must be freed in deinit. False for string-literal labels.
    owned_label: bool = false,
    /// Piano-roll sequencer. Set after the Rack lands on the heap so the
    /// self-referential synth pointer is stable.
    pattern_player: ?PatternPlayer = null,

    pub fn deinit(self: *Rack, allocator: std.mem.Allocator) void {
        if (self.owned_label) allocator.free(self.label);
        if (self.frozen_state.len > 0) allocator.free(self.frozen_state);
        self.instrument.deinit();
        self.fx.deinit(allocator);
    }

    /// Deep-copies this rack for track duplication: fresh heap allocations
    /// for every owned buffer (pad audio, delay/reverb lines) so the two
    /// racks share no memory and can be torn down independently. FX buffer
    /// *contents* (reverb tail, delay line) aren't preserved - only their
    /// parameters - matching what project save/load already does.
    pub fn dupe(self: *const Rack, allocator: std.mem.Allocator, sr: u32, transport: *const Transport) !*Rack {
        const rack = try allocator.create(Rack);
        errdefer allocator.destroy(rack);
        const label = try allocator.dupe(u8, self.label);
        var label_owned = true;
        errdefer if (label_owned) allocator.free(label);
        const frozen_state = try allocator.dupe(u8, self.frozen_state);
        var frozen_state_owned = true;
        errdefer if (frozen_state_owned) allocator.free(frozen_state);
        rack.* = .{
            .instrument = .empty,
            .label = label,
            .owned_label = true,
            .frozen_state = frozen_state,
            .frozen_track = self.frozen_track,
            .rendered_loop = self.rendered_loop,
        };
        label_owned = false;
        frozen_state_owned = false;
        errdefer rack.deinit(allocator);

        switch (self.instrument) {
            // `audio` carries no payload to copy - the clips the duplicate
            // plays live on the arrangement lane, not in the rack.
            .empty, .audio => {
                rack.instrument = self.instrument;
            },
            .poly_synth => |*s| {
                const synth = try s.dupe();
                rack.instrument = .{ .poly_synth = synth };
                rack.instrument.poly_synth.attachTransport(transport);
            },
            .sampler => |*s| {
                const sampler = try s.dupe();
                rack.instrument = .{ .sampler = sampler };
            },
            .drum_machine => |*dm| {
                const drum_machine = try dm.dupe();
                rack.instrument = .{ .drum_machine = drum_machine };
                // Unfreeze destroys the source session as soon as the copy is installed.
                rack.instrument.drum_machine.transport = transport;
            },
            .slicer => |*sl| {
                const slicer = try sl.dupe();
                rack.instrument = .{ .slicer = slicer };
                rack.instrument.slicer.transport = transport;
            },
            .clap => |plugin| {
                const copy = try ClapPlugin.load(allocator, plugin.pluginPath(), plugin.id(), sr);
                var copy_owned = true;
                errdefer if (copy_owned) copy.deinit();
                copy.attachTransport(transport);
                if (try plugin.saveState(allocator)) |state| {
                    defer allocator.free(state);
                    _ = try copy.loadState(state);
                }
                rack.instrument = .{ .clap = copy };
                copy_owned = false;
            },
            .vst3 => |plugin| {
                const copy = try Vst3Plugin.load(allocator, plugin.pluginPath(), plugin.classId(), sr, true);
                var copy_owned = true;
                errdefer if (copy_owned) copy.deinit();
                copy.attachTransport(transport);
                const component = try plugin.saveComponentState(allocator);
                defer allocator.free(component);
                const controller = try plugin.saveControllerState(allocator);
                defer if (controller) |c| allocator.free(c);
                try copy.loadState(component, controller orelse &.{});
                rack.instrument = .{ .vst3 = copy };
                copy_owned = false;
            },
            inline .soundfont, .acoustic => |*sf, tag| {
                const copy = try sf.dupe();
                rack.instrument = @unionInit(Instrument, @tagName(tag), copy);
            },
        }
        // Set AFTER the instrument lands in the heap rack - the player holds
        // a pointer into it (same rule as Session.setInstrument).
        if (self.pattern_player) |*pp| {
            var new_pp = PatternPlayer.init(rack.instrument.device().?, transport);
            new_pp.copyLiveFrom(pp);
            rack.pattern_player = new_pp;
        }

        rack.fx = try self.fx.dupe(allocator, sr);

        return rack;
    }

    /// Capacity every `chain()` scratch buffer needs: pattern player +
    /// instrument + a full FX chain.
    pub const chain_cap = Fx.max_units + 2;

    pub const ModTarget = struct {
        instance_id: u32 = 0,
        param_id: u16,

        pub fn eql(a: ModTarget, b: ModTarget) bool {
            return a.instance_id == b.instance_id and a.param_id == b.param_id;
        }
    };

    /// Runtime modulation destinations for this rack. Instrument fields lead,
    /// followed by each existing native FX unit in signal-flow order.
    pub fn modTargetCount(self: *const Rack) usize {
        var count: usize = PolySynth.mod_dest_ids.len;
        for (self.fx.units.items) |unit| {
            for (0..fx_params.paramCount(unit.kind())) |idx| {
                if (fx_params.isAutomatable(unit.kind(), idx)) count += 1;
            }
        }
        return count;
    }

    pub fn modTargetAt(self: *const Rack, wanted: usize) ?ModTarget {
        if (wanted < PolySynth.mod_dest_ids.len)
            return .{ .param_id = PolySynth.mod_dest_ids[wanted] };
        var at = wanted - PolySynth.mod_dest_ids.len;
        for (self.fx.units.items) |unit| {
            for (0..fx_params.paramCount(unit.kind())) |idx| {
                if (!fx_params.isAutomatable(unit.kind(), idx)) continue;
                if (at == 0) return .{ .instance_id = unit.instance_id, .param_id = @intCast(idx) };
                at -= 1;
            }
        }
        return null;
    }

    pub fn modTargetIndex(self: *const Rack, target: ModTarget) ?usize {
        for (0..self.modTargetCount()) |idx|
            if (ModTarget.eql(self.modTargetAt(idx).?, target)) return idx;
        return null;
    }

    pub fn writeModTargetLabel(self: *const Rack, target: ModTarget, w: *std.Io.Writer) !void {
        if (target.instance_id == 0) return w.writeAll(PolySynth.modDestLabel(target.param_id));
        const unit = self.fx.findInstance(target.instance_id) orelse return w.writeAll("missing FX");
        if (!fx_params.isAutomatable(unit.kind(), target.param_id)) return w.writeAll("missing FX param");
        try w.print("{s} {d} / {s}", .{ @tagName(unit.kind()), target.instance_id, fx_params.paramName(&unit.payload, target.param_id) });
    }

    /// Fills `buf` with [pattern_player?, instrument, ...fx] in signal-flow
    /// order and returns the used slice. Caller must keep `buf` alive for as
    /// long as the slice is passed to the engine.
    pub fn chain(self: *Rack, buf: *[chain_cap]dsp.Device) []const dsp.Device {
        // zig fmt: off
        var len: usize = 0;
        if (self.pattern_player) |*pp| { buf[len] = pp.device(); len += 1; }
        if (self.instrument.device()) |dev| { buf[len] = dev; len += 1; }
        const mod_bus: ?*const FxModBus = switch (self.instrument) {
            .poly_synth => |*s| &s.fx_mod_bus,
            else => null,
        };
        for (self.fx.units.items) |unit| unit.mod_bus = mod_bus;
        var fx_buf: [Fx.max_units]dsp.Device = undefined;
        for (self.fx.chain(&fx_buf)) |dev| { buf[len] = dev; len += 1; }
        return buf[0..len];
    }

    /// Same shape as `chain()`, parallel slot-for-slot - a pattern-player or
    /// instrument slot is never a sidechain-detector consumer (null), only
    /// `fx`'s own units can be. Callers push this to `Engine.
    /// setTrackSidechainSources` alongside `chain()`'s own `setTrackChain`.
    pub fn sidechainSources(self: *Rack, buf: *[chain_cap]?Compressor.SidechainSource) []const ?Compressor.SidechainSource {
        var len: usize = 0;
        if (self.pattern_player != null) { buf[len] = null; len += 1; }
        if (self.instrument.device() != null) { buf[len] = null; len += 1; }
        var fx_buf: [Fx.max_units]?Compressor.SidechainSource = undefined;
        for (self.fx.sidechainSources(&fx_buf)) |src| { buf[len] = src; len += 1; }
        // zig fmt: on
        return buf[0..len];
    }
};

test "sidechain ducks only with a live detector, including during bypass fades" {
    var fx = Fx{};
    defer fx.deinit(std.testing.allocator);
    const unit = try fx.insert(std.testing.allocator, 0, .sidechain, 48_000);
    const detector = [_]types.Sample{1.0} ** 1024;
    var audio = detector;
    const dev = unit.device();
    dev.process(&audio);
    try std.testing.expectEqualSlices(types.Sample, &detector, &audio);

    unit.setBypassed(true);
    unit.bypassed = false;
    dev.sendEvent(.{ .set_sidechain_buf = .{ .buf = &detector } });
    dev.process(&audio);
    try std.testing.expect(audio[1023] < 0.5);

    audio = detector;
    dev.process(&audio);
    try std.testing.expectEqualSlices(types.Sample, &detector, &audio);
    try std.testing.expectEqual(@as(f32, 0), unit.payload.sidechain.gain_reduction_db);
}

test "chain follows insertion order, not a fixed slot order" {
    var rack = Rack{
        .instrument = .{ .poly_synth = try PolySynth.init(std.testing.allocator, 48_000) },
        .label = "test",
    };
    defer rack.fx.deinit(std.testing.allocator);
    defer rack.instrument.deinit();

    // Insert an EQ, then a comp *in front of it* - the old fixed rack would
    // zig fmt: off
    // have forced comp → eq; the chain must play them as ordered.
    const eq   = try rack.fx.insert(std.testing.allocator, 0, .eq, 48_000);
    const comp = try rack.fx.insert(std.testing.allocator, 0, .comp, 48_000);

    var buf: [Rack.chain_cap]dsp.Device = undefined;
    const ch = rack.chain(&buf);

    // No pattern_player → synth at [0], comp at [1], eq at [2].
    try std.testing.expectEqual(@as(usize, 3), ch.len);
    try std.testing.expectEqual(
        @as(*anyopaque, @ptrCast(&rack.instrument.poly_synth)), ch[0].ptr,
    );
    try std.testing.expectEqual(
        @as(*anyopaque, @ptrCast(&comp.payload.comp)), ch[1].ptr,
    );
    try std.testing.expectEqual(
        @as(*anyopaque, @ptrCast(&eq.payload.eq)), ch[2].ptr,
        // zig fmt: on
    );
}

test "FX instance IDs survive reorder and duplication" {
    var fx: Fx = .{};
    defer fx.deinit(std.testing.allocator);
    const comp = try fx.insert(std.testing.allocator, 0, .comp, 48_000);
    const delay = try fx.insert(std.testing.allocator, 1, .delay, 48_000);
    const comp_id = comp.instance_id;
    const delay_id = delay.instance_id;
    fx.swap(0, 1);
    try std.testing.expectEqual(delay_id, fx.units.items[0].instance_id);
    try std.testing.expectEqual(comp_id, fx.units.items[1].instance_id);

    var copy = try fx.dupe(std.testing.allocator, 48_000);
    defer copy.deinit(std.testing.allocator);
    try std.testing.expect(copy.findInstance(comp_id) != null);
    try std.testing.expect(copy.findInstance(delay_id) != null);
}

test "removing an FX unit does not hand its identity to a survivor" {
    var fx: Fx = .{};
    defer fx.deinit(std.testing.allocator);
    const comp = try fx.insert(std.testing.allocator, 0, .comp, 48_000);
    const sat = try fx.insert(std.testing.allocator, 1, .sat, 48_000);
    const dead_id = comp.instance_id;
    const sat_id = sat.instance_id;
    sat.payload.sat.mix = 0.25;

    fx.remove(std.testing.allocator, 0);

    // The saturator moved from slot 1 to slot 0 but is still itself, and the
    // compressor's id resolves to nothing rather than to its old neighbour.
    try std.testing.expectEqual(sat_id, fx.units.items[0].instance_id);
    try std.testing.expectEqual(@as(?*FxUnit, null), fx.findInstance(dead_id));

    // Automation still addressed to the removed unit has to stay inert. The
    // same event aimed at the survivor's own id must still land, or this
    // would pass by doing nothing at all.
    const mix_param = 2; // sat_specs[2]
    fx.units.items[0].handleEvent(.{ .automation_param = .{
        .instance_id = dead_id,
        .id = mix_param,
        .value = 1.0,
    } });
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), fx.units.items[0].payload.sat.mix, 1e-6);
    fx.units.items[0].handleEvent(.{ .automation_param = .{
        .instance_id = sat_id,
        .id = mix_param,
        .value = 1.0,
    } });
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), fx.units.items[0].payload.sat.mix, 1e-6);

    // A unit added afterwards must not inherit the dead id either.
    const added = try fx.insert(std.testing.allocator, 1, .delay, 48_000);
    try std.testing.expect(added.instance_id != dead_id);
}

test "rack auto-pan follows tempo changes inside blocks and automation slices" {
    var transport: Transport = .{ .sample_rate = 8, .tempo_bpm = 120, .playing = true };
    transport.setTempoPoint(.{ .beat = 1, .bpm = 60 });
    var fx: Fx = .{};
    defer fx.deinit(std.testing.allocator);
    const unit = try fx.insert(std.testing.allocator, 0, .auto_pan, 8);
    fx.attachTransport(&transport);
    const dev = unit.device();
    var whole = [_]f32{ 1, 1 } ** 8;
    var split = whole;
    dev.process(&whole);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), unit.payload.auto_pan.lfo.phase, 1e-6);
    dev.reset();
    dev.processAt(split[0..6], 0);
    dev.processAt(split[6..], 3);
    try std.testing.expectEqualSlices(f32, &whole, &split);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), unit.payload.auto_pan.lfo.phase, 1e-6);
}

test "rack FX consumes modulation for its stable instance only" {
    var fx: Fx = .{};
    defer fx.deinit(std.testing.allocator);
    const sat = try fx.insert(std.testing.allocator, 0, .sat, 48_000);
    sat.payload.sat.mix = 0.0;
    var bus: FxModBus = .{};
    sat.mod_bus = &bus;

    // Long enough buffers to read past the saturator's oversampling delay,
    // and the tail of each is what gets compared.
    var dry: [128]types.Sample = @splat(0.1);
    sat.device().process(&dry);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), dry[dry.len - 1], 1e-6);

    bus.add(sat.instance_id, 2, 1.0);
    var wet: [128]types.Sample = @splat(0.1);
    sat.device().process(&wet);
    try std.testing.expect(wet[wet.len - 1] > dry[dry.len - 1]);
    try std.testing.expectEqual(@as(f32, 0.0), sat.payload.sat.mix);
}

test "rack modulation targets enumerate existing FX instances and fields" {
    var rack = Rack{
        .instrument = .{ .poly_synth = try PolySynth.init(std.testing.allocator, 48_000) },
        .label = "test",
    };
    defer rack.deinit(std.testing.allocator);
    const first = try rack.fx.insert(std.testing.allocator, 0, .sat, 48_000);
    const second = try rack.fx.insert(std.testing.allocator, 1, .sat, 48_000);

    const synth_count = PolySynth.mod_dest_ids.len;
    try std.testing.expectEqual(synth_count + 2 * fx_params.sat_specs.len, rack.modTargetCount());
    try std.testing.expectEqual(
        Rack.ModTarget{ .instance_id = first.instance_id, .param_id = 0 },
        rack.modTargetAt(synth_count).?,
    );
    try std.testing.expectEqual(
        Rack.ModTarget{ .instance_id = second.instance_id, .param_id = 0 },
        rack.modTargetAt(synth_count + fx_params.sat_specs.len).?,
    );
}

test "Fx: duplicates allowed, bypass skips, remove frees, cap enforced" {
    const allocator = std.testing.allocator;
    var fx: Fx = .{};
    defer fx.deinit(allocator);

    // Two saturators in one chain - impossible with the fixed rack.
    _ = try fx.insert(allocator, 0, .sat, 48_000);
    _ = try fx.insert(allocator, 1, .sat, 48_000);
    var buf: [Fx.max_units]dsp.Device = undefined;
    try std.testing.expectEqual(@as(usize, 2), fx.chain(&buf).len);

    // Bypassed units stay in the chain (they fade themselves out), so the
    // device count does not change.
    fx.units.items[0].setBypassed(true);
    try std.testing.expectEqual(@as(usize, 2), fx.chain(&buf).len);

    fx.remove(allocator, 0);
    try std.testing.expectEqual(@as(usize, 1), fx.units.items.len);
    try std.testing.expectEqual(FxKind.sat, fx.units.items[0].kind());

    for (fx.units.items.len..Fx.max_units) |_| _ = try fx.insert(allocator, 0, .crush, 48_000);
    try std.testing.expectError(error.ChainFull, fx.insert(allocator, 0, .gate, 48_000));
}

test "Fx.swap reorders without moving unit memory" {
    const allocator = std.testing.allocator;
    var fx: Fx = .{};
    defer fx.deinit(allocator);

    const a = try fx.insert(allocator, 0, .comp, 48_000);
    const b = try fx.insert(allocator, 1, .eq, 48_000);
    fx.swap(0, 1);
    try std.testing.expectEqual(b, fx.units.items[0]);
    try std.testing.expectEqual(a, fx.units.items[1]);

    var buf: [Fx.max_units]dsp.Device = undefined;
    const ch = fx.chain(&buf);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&b.payload.eq)), ch[0].ptr);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&a.payload.comp)), ch[1].ptr);
}

test "Fx.dupe deep-copies params and heap buffers independently (used by undo's FX snapshot)" {
    const allocator = std.testing.allocator;
    var fx: Fx = .{};
    defer fx.deinit(allocator);

    const comp = try fx.insert(allocator, 0, .comp, 48_000);
    comp.payload.comp.threshold_db = -12.0;
    const delay = try fx.insert(allocator, 1, .delay, 48_000);
    delay.payload.delay.feedback = 0.42;
    delay.setBypassed(true);

    var dup = try fx.dupe(allocator, 48_000);
    defer dup.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), dup.units.items.len);
    try std.testing.expectEqual(@as(f32, -12.0), dup.units.items[0].payload.comp.threshold_db);
    try std.testing.expectEqual(@as(f32, 0.42), dup.units.items[1].payload.delay.feedback);
    try std.testing.expect(dup.units.items[1].bypassed);

    // Distinct unit + line memory - freeing one chain must not touch the
    // other's buffers (the crash-if-it-aliased check).
    try std.testing.expect(dup.units.items[1] != delay);
    try std.testing.expect(dup.units.items[1].payload.delay.lines[0].ptr != delay.payload.delay.lines[0].ptr);

    // Mutating the original after the dupe doesn't leak into the copy.
    comp.payload.comp.threshold_db = -30.0;
    try std.testing.expectEqual(@as(f32, -12.0), dup.units.items[0].payload.comp.threshold_db);
}

const internal_fx_kinds = [_]FxKind{
    .gate,     .comp,    .sidechain, .mb_comp, .ott,     .limiter, .transient_shaper, .eq,          .filter, .crossover, .utility, .stereo_width, .auto_pan, .sat, .crush,
    .expander, .clipper, .chorus,    .phaser,  .flanger, .tape,    .freq_shift,       .pitch_shift, .delay,  .reverb,    .amp,
};

test "Fx.dupe preserves every built-in control in an undo snapshot" {
    const allocator = std.testing.allocator;
    for (internal_fx_kinds) |kind| {
        var source = try Fx.initPayload(allocator, kind, 48_000);
        defer source.deinit(allocator);
        const count = fx_params.paramCount(kind);
        for (0..count) |i| {
            if (!fx_params.isAutomatable(kind, i)) continue;
            const range = fx_params.paramRange(&source, i);
            const value = if (fx_params.getParam(&source, i) == range[1]) range[0] else range[1];
            fx_params.setParamAbsolute(&source, i, value);
        }
        var copy = try source.dupe(allocator, 48_000);
        defer copy.deinit(allocator);
        for (0..count) |i| {
            if (!fx_params.isAutomatable(kind, i)) continue;
            try std.testing.expectEqual(fx_params.getParam(&source, i), fx_params.getParam(&copy, i));
        }
    }
}

test "Fx.dupe settles a pending bypass fade in the undo snapshot" {
    const allocator = std.testing.allocator;
    var fx: Fx = .{};
    defer fx.deinit(allocator);
    const unit = try fx.insert(allocator, 0, .utility, 48_000);
    unit.payload.utility.gain_db = -24;
    unit.bypassed = true;
    var copy = try fx.dupe(allocator, 48_000);
    defer copy.deinit(allocator);
    var buf = [_]f32{ 0.5, -0.5 };
    copy.units.items[0].device().process(&buf);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, -0.5 }, &buf);
    try std.testing.expectEqual(@as(f32, 1), unit.wet);
}

test "Fx.dupe leaves a tempo synced Auto Pan independent of the old transport" {
    const allocator = std.testing.allocator;
    var transport: Transport = .{ .sample_rate = 48_000, .tempo_bpm = 120 };
    var source = try Fx.initPayload(allocator, .auto_pan, 48_000);
    defer source.deinit(allocator);
    var expected = source.auto_pan;
    source.auto_pan.attachTransport(&transport);
    var copy = try source.dupe(allocator, 48_000);
    defer copy.deinit(allocator);
    // Until the new project attaches, use the copied free-running rate.
    var a = [_]f32{1} ** 480;
    var b = a;
    copy.device().process(&a);
    expected.processBlock(&b);
    try std.testing.expectEqual(b[b.len - 1], a[a.len - 1]);
}

test "Fx.dupe retunes built-in effects to the destination sample rate" {
    const allocator = std.testing.allocator;
    for (internal_fx_kinds) |kind| {
        var source = try Fx.initPayload(allocator, kind, 44_100);
        defer source.deinit(allocator);
        var target = try Fx.initPayload(allocator, kind, 96_000);
        defer target.deinit(allocator);
        for ([_]*FxPayload{ &source, &target }) |p| switch (p.*) {
            .eq => |*eq| {
                eq.setGain(3, 10);
                eq.setAnalog(true);
                eq.setAutoGain(true);
            },
            .freq_shift => |*f| f.shift_hz = 200,
            .transient_shaper => |*t| t.attack = 0.6,
            .pitch_shift => |*ps| ps.semitones = 7,
            .limiter => |*lim| lim.lookahead_ms = 1,
            .crossover => |*c| c.setXovers(3000, 9000),
            .mb_comp => |*m| m.setXovers(3000, 9000),
            else => {},
        };
        var copy = try source.dupe(allocator, 96_000);
        defer copy.deinit(allocator);
        var a: [2048]f32 = undefined;
        for (&a, 0..) |*x, i| x.* = 0.5 * @cos(@as(f32, @floatFromInt(i / 2)) * 0.1);
        var b = a;
        copy.device().process(&a);
        target.device().process(&b);
        errdefer std.debug.print("sample rate mismatch in {s}\n", .{@tagName(kind)});
        try std.testing.expectEqual(copy.device().latencyFrames(), target.device().latencyFrames());
        for (a, b) |got, want| try std.testing.expectApproxEqAbs(want, got, 1e-6);
    }
}

test "every FX payload stays finite when constructed with zero sample rate" {
    const allocator = std.testing.allocator;
    for (internal_fx_kinds) |kind| {
        var payload = try Fx.initPayload(allocator, kind, 0);
        defer payload.deinit(allocator);
        var buf = [_]f32{ 0.25, -0.25, 0.5, -0.5 };
        payload.device().process(&buf);
        for (buf) |sample| try std.testing.expect(std.math.isFinite(sample));
    }
}

test "every internal FX default keeps normal audio audible, finite, and bounded" {
    const allocator = std.testing.allocator;
    for (internal_fx_kinds) |kind| {
        var payload = try Fx.initPayload(allocator, kind, 48_000);
        defer payload.deinit(allocator);
        switch (payload) {
            .delay => |delay| try std.testing.expectApproxEqAbs(@as(f32, 0.25), delay.time_s, 1e-6),
            .ott => |ott| try std.testing.expectApproxEqAbs(@as(f32, 0.1), ott.depth(), 1e-6),
            else => {},
        }
        var fx: Fx = .{};
        defer fx.deinit(allocator);
        const unit = try fx.insert(allocator, 0, kind, 48_000);
        for (0..fx_params.paramCount(kind)) |i| {
            try std.testing.expectEqual(fx_params.getParam(&payload, i), fx_params.getParam(&unit.payload, i));
        }
        // A half-second chord gives the time-based effects a chance to mix in.
        const Meter = @import("dsp/meter.zig").LoudnessMeter;
        var dry = Meter.init(48_000);
        var wet = Meter.init(48_000);
        var peak: f32 = 0;
        for (0..100) |block| {
            var buf: [480]f32 = undefined;
            for (0..240) |frame| {
                const t = @as(f32, @floatFromInt(block * 240 + frame)) * (2 * std.math.pi / 48_000.0);
                const x = 0.09 * (@sin(220 * t) + @sin(261.63 * t) + @sin(329.63 * t));
                buf[2 * frame ..][0..2].* = .{ x, x };
            }
            dry.push(&buf);
            unit.device().process(&buf);
            wet.push(&buf);
            for (buf) |sample| {
                try std.testing.expect(std.math.isFinite(sample));
                peak = @max(peak, @abs(sample));
            }
        }
        const change = wet.integrated() - dry.integrated();
        errdefer std.debug.print("{s} peak {d}, change {d} LU\n", .{ @tagName(kind), peak, change });
        try std.testing.expect(peak > 0.001 and peak < 1);
        try std.testing.expect(@abs(change) <= 3);
    }
}

test "every internal FX stays finite at its parameter extremes" {
    const allocator = std.testing.allocator;
    for (internal_fx_kinds) |kind| {
        const n = fx_params.paramCount(kind);
        // One param at each end at a time, then everything at once - a
        // feedback path only runs away when its own param is at the limit,
        // and some only when a neighbour is too (delay time + feedback).
        for (0..2 * n + 2) |combo| {
            var payload = try Fx.initPayload(allocator, kind, 48_000);
            defer payload.deinit(allocator);
            for (0..n) |idx| {
                if (!fx_params.isAutomatable(kind, idx)) continue;
                const r = fx_params.paramRange(&payload, idx);
                const end: f32 = if (combo >= 2 * n) (if (combo == 2 * n) r[0] else r[1]) else blk: {
                    if (idx != combo / 2) continue;
                    break :blk if (combo % 2 == 0) r[0] else r[1];
                };
                fx_params.setParamAbsolute(&payload, idx, end);
            }
            // Long enough for a runaway feedback loop to reach infinity.
            var buf: [512]f32 = undefined;
            for (0..64) |block| {
                for (&buf, 0..) |*sample, i| sample.* = 0.5 * @sin(@as(f32, @floatFromInt(block * 256 + i / 2)) * 0.1);
                payload.device().process(&buf);
                for (buf) |sample| {
                    if (!std.math.isFinite(sample)) {
                        std.debug.print("{s} combo {d} block {d} produced {d}\n", .{ @tagName(kind), combo, block, sample });
                        return error.NonFiniteOutput;
                    }
                }
            }
        }
    }
}

test "bypassed internal FX leave audio bit-identical" {
    const allocator = std.testing.allocator;
    var fx: Fx = .{};
    defer fx.deinit(allocator);
    for (internal_fx_kinds) |kind| (try fx.insert(allocator, fx.units.items.len, kind, 48_000)).setBypassed(true);

    var chain_buf: [Fx.max_units]dsp.Device = undefined;
    try std.testing.expectEqual(internal_fx_kinds.len, fx.chain(&chain_buf).len);
    var audio = [_]f32{ 0.25, -0.5, 0.75, -1.0 };
    const expected = audio;
    for (fx.chain(&chain_buf)) |device| device.process(&audio);
    try std.testing.expectEqualSlices(f32, &expected, &audio);
}

test "toggling bypass ramps instead of stepping the signal" {
    const allocator = std.testing.allocator;
    var fx: Fx = .{};
    defer fx.deinit(allocator);

    // A utility at -24dB: bypassing it is a 24dB jump if nothing fades.
    const unit = try fx.insert(allocator, 0, .utility, 48_000);
    unit.payload.utility.gain_db = -24.0;

    var chain_buf: [Fx.max_units]dsp.Device = undefined;
    const chain = fx.chain(&chain_buf);

    var audio = [_]f32{1.0} ** 64;
    for (chain) |device| device.process(&audio);
    const active = audio[62];
    try std.testing.expect(active < 0.1); // the gain really is applied

    // Now bypass it: the first frames after the toggle must stay near the
    // processed level and climb from there, not jump straight to dry.
    unit.bypassed = true;
    @memset(&audio, 1.0);
    for (chain) |device| device.process(&audio);
    try std.testing.expect(audio[0] < active * 2.0);
    try std.testing.expect(audio[62] > audio[0]);
    try std.testing.expect(audio[62] < 1.0); // 32 frames is well short of the full fade

    // Left running, it settles at exactly dry and stops touching the buffer.
    for (0..20) |_| {
        @memset(&audio, 1.0);
        for (chain) |device| device.process(&audio);
    }
    for (audio) |s| try std.testing.expectEqual(@as(f32, 1.0), s);
    try std.testing.expectEqual(@as(u32, 0), chain[0].latencyFrames());
}

test "drum_machine Instrument variant: device ptr stable inside heap Rack" {
    var transport: Transport = .{ .sample_rate = 48_000 };

    // zig fmt: off
    const rack = try std.testing.allocator.create(Rack);
    defer { rack.deinit(std.testing.allocator); std.testing.allocator.destroy(rack); }

    rack.* = .{
        .instrument = .{ .drum_machine = try DrumMachine.init(
            std.testing.allocator, 48_000, &transport,
        ) },
        .label = "drums",
    };

    var buf: [Rack.chain_cap]dsp.Device = undefined;
    const ch = rack.chain(&buf);

    try std.testing.expectEqual(@as(usize, 1), ch.len);
    // device() must point into the heap-allocated Rack, not a stack copy
    try std.testing.expectEqual(
        @as(*anyopaque, @ptrCast(&rack.instrument.drum_machine)), ch[0].ptr,
        // zig fmt: on
    );
}

fn dupeDrumRackForAllocationTest(allocator: std.mem.Allocator) !void {
    var transport: Transport = .{ .sample_rate = 48_000 };
    const drum_machine = try DrumMachine.init(allocator, 48_000, &transport);
    var rack: Rack = .{ .instrument = .{ .drum_machine = drum_machine }, .label = "drums" };
    defer rack.deinit(allocator);

    const copy = try rack.dupe(allocator, 48_000, &transport);
    copy.deinit(allocator);
    allocator.destroy(copy);
}

test "rack duplication binds drum and slicer playback to the destination transport" {
    const allocator = std.testing.allocator;
    var source: Transport = .{ .sample_rate = 48_000 };
    var live: Transport = .{ .sample_rate = 48_000 };
    inline for (.{ "drum_machine", "slicer" }) |kind| {
        const instrument = try @FieldType(Instrument, kind).init(allocator, 48_000, &source);
        var rack: Rack = .{ .instrument = @unionInit(Instrument, kind, instrument), .label = kind };
        defer rack.deinit(allocator);
        const copy = try rack.dupe(allocator, 48_000, &live);
        defer allocator.destroy(copy);
        defer copy.deinit(allocator);
        try std.testing.expect(@field(copy.instrument, kind).transport == &live);
        try std.testing.expect(@field(rack.instrument, kind).transport == &source);
    }
}

test "rack duplication cleans partial instruments after allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, dupeDrumRackForAllocationTest, .{});
}

test "modulating a cross-clamped param pair puts both bases back" {
    // `withModulation` saves each modulated param's base, writes the
    // modulated value, and writes the base back after the block. That round
    // trip is not the identity for a param whose setter clamps against a
    // sibling: the crossover's `setXoverLo` clamps against `xover_hi_hz`,
    // which is still holding *its* modulated value when lo is restored. The
    // base then comes back clamped, and ratchets further every block.
    var fx: Fx = .{};
    defer fx.deinit(std.testing.allocator);
    const xo = try fx.insert(std.testing.allocator, 0, .crossover, 48_000);
    var bus: FxModBus = .{};
    xo.mod_bus = &bus;
    const lo = xo.payload.crossover.xover_lo_hz;
    const hi = xo.payload.crossover.xover_hi_hz;
    bus.add(xo.instance_id, 0, -1.0); // xover-lo, hard down
    bus.add(xo.instance_id, 1, -1.0); // xover-hi, hard down

    var buf: [64]types.Sample = @splat(0.1);
    for (0..4) |_| xo.device().process(&buf);

    try std.testing.expectApproxEqAbs(lo, xo.payload.crossover.xover_lo_hz, 1e-3);
    try std.testing.expectApproxEqAbs(hi, xo.payload.crossover.xover_hi_hz, 1e-3);
}

test "a long bypass cannot postpone an echo until the effect returns" {
    var fx: Fx = .{};
    defer fx.deinit(std.testing.allocator);
    const unit = try fx.insert(std.testing.allocator, 0, .delay, 48_000);
    unit.payload.delay.mix = 1;
    unit.payload.delay.feedback = 0;
    unit.payload.delay.time_s = 0.02;
    var hit = [_]f32{ 1, -0.5 };
    unit.device().process(&hit);
    unit.bypassed = true;
    var silence = [_]f32{0} ** 512;
    for (0..100) |_| unit.device().process(&silence);
    unit.bypassed = false;
    for (0..8) |_| {
        unit.device().process(&silence);
        for (silence) |x| try std.testing.expectEqual(@as(f32, 0), x);
    }
}

test "copying tape copies its settings without past audio" {
    var fx: Fx = .{};
    defer fx.deinit(std.testing.allocator);
    const unit = try fx.insert(std.testing.allocator, 0, .tape, 48_000);
    unit.payload.tape.wow_depth = 0;
    unit.payload.tape.flutter_depth = 0;
    var hit = [_]f32{ 1, -0.5 };
    unit.device().process(&hit);
    const copy = try fx.insertDupe(std.testing.allocator, 1, unit, 48_000);
    var silence = [_]f32{0} ** (Tape.len * 2);
    copy.device().process(&silence);
    for (silence) |x| try std.testing.expectEqual(@as(f32, 0), x);
    unit.device().process(&silence);
    try std.testing.expectEqual(@as(f32, 1), silence[Tape.len - 2]);
}

test "temporary EQ modulation preserves the saved kind, slope, dynamics and solo" {
    var fx: Fx = .{};
    defer fx.deinit(std.testing.allocator);
    const unit = try fx.insert(std.testing.allocator, 0, .eq, 48_000);
    var bus: FxModBus = .{};
    unit.mod_bus = &bus;
    const eq = &unit.payload.eq;
    eq.setGain(0, -6);
    eq.setDynEnabled(0, true);
    eq.setSolo(1, true);
    bus.add(unit.instance_id, fx_params.eq_field_kind, 1.0 / 6.0);
    bus.add(unit.instance_id, fx_params.eq_field_gain, 1);
    bus.add(unit.instance_id, fx_params.eq_field_solo, 1);
    var buf = [_]f32{0} ** 1024;
    unit.device().process(&buf);
    try std.testing.expectEqual(.peak, eq.bands[0].kind);
    try std.testing.expectEqual(@as(f32, -6), eq.bands[0].gain_db);
    try std.testing.expectEqual(@as(u8, 1), eq.bands[0].slope);
    try std.testing.expect(eq.bands[0].dyn_enabled);
    try std.testing.expect(eq.bands[1].solo);
}

test "tube saturator preserves bass across project rates and copies" {
    const allocator = std.testing.allocator;
    var source = try Fx.initPayload(allocator, .sat, 48_000);
    source.sat.shape = 1;
    var copy = try source.dupe(allocator, 192_000);
    var target = try Fx.initPayload(allocator, .sat, 192_000);
    target.sat.shape = 1;

    const measure = struct {
        fn rms(sat: *Saturator, sr: usize) f32 {
            var tone: [3840 * 2]types.Sample = undefined;
            const period = sr / 50;
            for (0..period) |i| {
                const x = 0.01 * @sin(2 * std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(period)));
                tone[2 * i] = x;
                tone[2 * i + 1] = x;
            }
            var buf: [tone.len]types.Sample = undefined;
            for (0..6) |_| {
                @memcpy(buf[0 .. 2 * period], tone[0 .. 2 * period]);
                sat.processBlock(buf[0 .. 2 * period]);
            }
            var power: f32 = 0;
            for (buf[0 .. 2 * period]) |x| power += x * x;
            return @sqrt(power / @as(f32, @floatFromInt(2 * period)));
        }
    };
    const reference = measure.rms(&source.sat, 48_000);
    try std.testing.expectApproxEqRel(reference, measure.rms(&target.sat, 192_000), 0.005);
    try std.testing.expectApproxEqRel(reference, measure.rms(&copy.sat, 192_000), 0.005);
}

test "modulating both crossover points uses the pair for the current block" {
    inline for (.{ FxKind.crossover, FxKind.mb_comp }) |kind| {
        var fx: Fx = .{};
        defer fx.deinit(std.testing.allocator);
        const unit = try fx.insert(std.testing.allocator, 0, kind, 48_000);
        if (kind == .crossover) unit.payload.crossover.low_solo = 1;
        var reference = @field(unit.payload, @tagName(kind));
        reference.setXovers(6000, 12000);

        var bus: FxModBus = .{};
        unit.mod_bus = &bus;
        bus.add(unit.instance_id, 0, (6000.0 - 200) / 19980.0);
        bus.add(unit.instance_id, 1, (12000.0 - 2000) / 19980.0);
        var actual = [_]types.Sample{0} ** 128;
        actual[0] = 0.5;
        var expected = actual;
        reference.processBlock(&expected);
        unit.device().process(&actual);
        for (expected, actual) |want, got| try std.testing.expectApproxEqAbs(want, got, 1e-5);
        try std.testing.expectEqual(@as(f32, 200), fx_params.getParam(&unit.payload, 0));
        try std.testing.expectEqual(@as(f32, 2000), fx_params.getParam(&unit.payload, 1));
    }
}

test "rack latency reflects modulation without changing the saved controls" {
    const cases = [_]struct { kind: FxKind, id: u16, amount: f32 }{
        .{ .kind = .pitch_shift, .id = 2, .amount = 1.0 / 24.0 },
        .{ .kind = .limiter, .id = 2, .amount = 0.5 },
        .{ .kind = .limiter, .id = 3, .amount = 1 },
        .{ .kind = .tape, .id = 4, .amount = -1 },
        .{ .kind = .sat, .id = 2, .amount = -1 },
    };
    for (cases) |case| {
        var fx: Fx = .{};
        defer fx.deinit(std.testing.allocator);
        const unit = try fx.insert(std.testing.allocator, 0, case.kind, 48_000);
        const ref = try fx.insert(std.testing.allocator, 1, case.kind, 48_000);
        var bus: FxModBus = .{};
        unit.mod_bus = &bus;
        const base = fx_params.getParam(&unit.payload, case.id);
        const range = fx_params.paramRange(&unit.payload, case.id);
        fx_params.setParamAbsolute(&ref.payload, case.id, base + case.amount * (range[1] - range[0]));
        const expected = ref.latencyFrames();
        try std.testing.expect(expected != unit.latencyFrames());
        bus.add(unit.instance_id, case.id, case.amount);
        try std.testing.expectEqual(expected, unit.latencyFrames());
        var buf = [_]types.Sample{0} ** 1024;
        unit.processBlock(&buf, 0);
        try std.testing.expectEqual(expected, unit.latencyFrames());
        try std.testing.expectEqual(base, fx_params.getParam(&unit.payload, case.id));
        unit.setBypassed(true);
        try std.testing.expectEqual(@as(u32, 0), unit.latencyFrames());
    }
}
