//! Drum-kit synthesis - the generators behind every factory kit flavour.
//!
//! These generators are richer than the first-iteration one-shots: layered
//! transients, inharmonic metal clusters, multi-burst claps, tuned bodies and
//! soft saturation. They run straight into pad buffers when the user picks a
//! kit (see `variants` and `DrumMachine.loadKitVariant`) - nothing is embedded
//! or read from disk. Keep them allocation-light and deterministic.
//!
//! `chipGen` is the deliberate exception and is poorer on purpose: it is a
//! console sound chip's three voices, quantised the way the hardware
//! quantises, because for that kit the limits are the instrument.

const std = @import("std");
const pad_mod = @import("pad.zig");

// ---------------------------------------------------------------------------
// Small DSP toolkit (allocation-free, sample-at-a-time)

const tau = 2.0 * std.math.pi;

/// One-pole low-pass with a high-pass complement.
const OnePole = struct {
    y: f32 = 0,
    fn lp(self: *OnePole, x: f32, alpha: f32) f32 {
        self.y += alpha * (x - self.y);
        return self.y;
    }
    /// High-pass = input minus the low-passed component.
    fn hp(self: *OnePole, x: f32, alpha: f32) f32 {
        return x - self.lp(x, alpha);
    }
};

/// Map a cutoff in Hz to a one-pole coefficient at sample rate `sr`.
fn cutoffAlpha(hz: f32, sr: f32) f32 {
    const c = tau * hz / sr;
    return std.math.clamp(c / (c + 1.0), 0.0, 1.0);
}

/// A damped mode driven by the strike or by noise. Scale the excitation
/// so a longer ring narrows the band without also boosting the wash.
const Resonator = struct {
    a: f32 = 0,
    b: f32 = 0,
    gain: f32 = 0,
    y1: f32 = 0,
    y2: f32 = 0,

    fn init(hz: f32, decay: f32, sr: f32) Resonator {
        if (hz <= 0 or hz >= 0.48 * sr) return .{};
        const phase = tau * hz / sr;
        const r = @exp(-decay / sr);
        return .{
            .a = 2 * r * @cos(phase),
            .b = r * r,
            .gain = @sin(phase) * @sqrt(2 * (1 - r * r)),
        };
    }

    fn tick(self: *Resonator, x: f32) f32 {
        const y = self.a * self.y1 - self.b * self.y2 + self.gain * x;
        self.y2 = self.y1;
        self.y1 = y;
        return y;
    }
};

fn expEnv(t: f32, rate: f32) f32 {
    return std.math.exp(-t * rate);
}

/// Symmetric soft clip; `drive` > 1 adds harmonics and glues transients.
fn saturate(x: f32, drive: f32) f32 {
    return std.math.tanh(x * drive);
}

/// Square wave from a normalised phase (0..1).
fn square(phase: f32) f32 {
    return if (phase - @floor(phase) < 0.5) 1.0 else -1.0;
}

fn frames(sr: u32, seconds: f32) usize {
    return @as(usize, @intFromFloat(seconds * @as(f32, @floatFromInt(sr)))) + 1;
}

/// Scale the buffer so its peak sits at `target` (no-op for silence). Keeps the
/// rendered kit at a consistent, near-full-scale level; per-pad balance is then
/// the pad's mixer gain (see `VariantSlot.gain`).
fn normalize(buf: []f32, target: f32) void {
    var peak: f32 = 0;
    for (buf) |s| peak = @max(peak, @abs(s));
    if (peak <= 1e-9) return;
    const g = target / peak;
    for (buf) |*s| s.* *= g;
}

// ---------------------------------------------------------------------------
// Generators

/// Pitch, beater and distortion settings for `kickGen`.
pub const KickParams = struct {
    /// Pitch sweeps from `freq_end + freq_start_add` down to `freq_end` Hz.
    freq_end: f32 = 58.0,
    shell: f32 = 0,
    grit: f32 = 0,
    /// Center of the resonant band feeding the distortion stage.
    grit_hz: f32 = 0,
    freq_start_add: f32 = 130.0,
    pitch_decay: f32 = 55.0,
    /// Fast pitch drop at the beater, separate from the slower bass sweep.
    punch_hz: f32 = 0,
    /// Sustained bass before release, independent of the pitch sweep.
    hold_s: f32 = 0,
    /// Length of the pitched, clipped attack of a hardcore kick.
    tok_s: f32 = 0,
    body_decay: f32 = 14.0,
    click_decay: f32 = 320.0,
    click_freq: f32 = 1700.0,
    click_mix: f32 = 0.6,
    drive: f32 = 2.6,
    dur_s: f32 = 0.30,
};

/// Layered kick: a pitch-swept sine body (saturated for punch) plus a short
/// noise+click transient at the attack.
fn kickGen(allocator: std.mem.Allocator, sr: u32, p: KickParams) std.mem.Allocator.Error![]f32 {
    const srf: f32 = @floatFromInt(sr);
    const buf = try allocator.alloc(f32, frames(sr, p.dur_s));
    var prng = std.Random.DefaultPrng.init(@intFromFloat(p.click_freq));
    const rand = prng.random();
    var phase: f32 = 0;
    var tok_phase: f32 = 0;
    var edge_hp: OnePole = .{};
    const edge_a = cutoffAlpha(520, srf);
    var bite = Resonator.init(p.grit_hz, 415, srf);
    var grit_hp: OnePole = .{};
    const grit_hp_a = cutoffAlpha(240, srf);
    var click_hp: OnePole = .{};
    const click_a = cutoffAlpha(1200.0, srf);
    var beater = Resonator.init(p.click_freq * 0.49, 1.8 * p.click_decay, srf);
    for (buf, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / srf;
        const freq = p.freq_end + p.freq_start_add * expEnv(t, p.pitch_decay) + p.punch_hz * expEnv(t, 590);
        // The shell outlasts the beater but dies before the fundamental.
        const shell = if (p.shell > 0) p.shell * (@sin(tau * 2.37 * p.freq_end * t) + 0.6 * @sin(tau * 4.12 * p.freq_end * t)) * expEnv(t, p.body_decay * 1.8) else 0;
        const sine = @sin(tau * phase);
        const body_env = expEnv(@max(0, t - p.hold_s), p.body_decay);
        const body = sine * body_env + shell;
        // Click: highpassed noise + bright sine, gone in a few ms.
        const click_env = expEnv(t, p.click_decay);
        const n = rand.float(f32) * 2 - 1;
        const click_raw = n * 0.6 + @sin(tau * p.click_freq * t) * 0.4;
        const click = click_hp.hp(click_raw, click_a) * click_env * p.click_mix;
        const punch = saturate(body, p.drive);
        // Drive the clipped edges separately so the sub stays solid.
        const grit = if (p.grit > 0) blk: {
            const edge = edge_hp.hp(punch, edge_a);
            const mids = bite.tick(edge);
            // Keep the fold locked to the kick after the short pitch fall.
            const fold = @sin(tau * phase * 2 + (p.drive + 3.2 * expEnv(t, 120)) * sine + 0.67 * mids);
            const rasp = n * (0.041 + 0.32 * @abs(edge));
            const bite_mix = 0.37 * edge + 0.24 * mids + 0.38 * fold + rasp;
            const growl = saturate(bite_mix, 5.2);
            const tail = @min(1, 0.5 * p.drive * body_env);
            break :blk grit_hp.hp(growl, grit_hp_a) * (1 - 0.75 * expEnv(t, 57)) * tail;
        } else 0;
        const knock = if (p.shell > 0) p.shell * (0.59 * beater.tick(n) + 0.36 * n) * expEnv(t, p.click_decay * 0.39) else 0;
        s.* = 0.9 * punch + p.grit * grit + click + knock;
        if (t < p.tok_s) {
            // Crossfade the high chirp into the sub as it settles.
            const tok = saturate(@sin(tau * tok_phase) + 0.14 * n, p.drive);
            tok_phase += p.click_freq * (0.41 + 0.59 * expEnv(t, 56)) / srf;
            const mix = @min(1, (p.tok_s - t) / 0.014);
            s.* = (1 - 0.73 * mix) * s.* + mix * p.click_mix * tok;
        }
        phase += freq / srf;
        if (phase >= 1.0) phase -= 1.0;
    }
    normalize(buf, 0.97);
    return buf;
}

/// Head, wires and room settings for `snareGen`.
pub const SnareParams = struct {
    tone1_hz: f32 = 185.0,
    snap: f32 = 0.18,
    /// Center of the first wire band. Zero uses a continuous noise envelope.
    wire_hz: f32 = 0,
    seed: u64 = 0x51a2,
    tone2_hz: f32 = 278.0,
    tone_decay: f32 = 24.0,
    /// An undamped resonant head can ring past the initial hit.
    tone2_decay: ?f32 = null,
    noise_decay: f32 = 17.0,
    /// Level of the snare wires relative to the head.
    snappy: f32 = 1,
    /// Second strike excites fresh noise so the two hits don't comb-filter.
    flam_s: f32 = 0,
    /// Hold a diffuse noise tail until the gate closes.
    gate_s: f32 = 0,
    drive: f32 = 1.4,
    dur_s: f32 = 0.27,
    /// Low-pass the wires and crack together. High-pass only the wires.
    lp_hz: f32 = 8500.0,
    hp_hz: f32 = 900.0,
};

/// Two-detuned-sine "shell" tone, exponentially decaying - shared by
/// snareGen and rimGen. Advances and wraps the caller's own phase
/// accumulators (`p1`/`p2`) in place.
///
/// `decay2` is the upper partial's own rate. On anything struck, the higher
/// mode is damped harder and dies first, which is why a drum reads as a drum
/// and not as a two-note chime; passing the same rate for both (what every
/// caller did before percussion needed otherwise) keeps the old behaviour.
fn twoToneBody(p1: *f32, p2: *f32, hz1: f32, hz2: f32, srf: f32, t: f32, decay: f32, decay2: f32) f32 {
    const tone = @sin(tau * p1.*) * 0.6 * expEnv(t, decay) + @sin(tau * p2.*) * 0.4 * expEnv(t, decay2);
    p1.* += hz1 / srf;
    p2.* += hz2 / srf;
    if (p1.* >= 1.0) p1.* -= 1.0;
    if (p2.* >= 1.0) p2.* -= 1.0;
    return tone;
}

/// Tuned two-tone shell plus bandpassed noise for the snares.
fn snareGen(allocator: std.mem.Allocator, sr: u32, p: SnareParams) std.mem.Allocator.Error![]f32 {
    const srf: f32 = @floatFromInt(sr);
    const buf = try allocator.alloc(f32, frames(sr, p.dur_s));
    var prng = std.Random.DefaultPrng.init(p.seed);
    const upper_decay = p.tone2_decay orelse p.tone_decay * (1 + p.snap);
    var wires = Resonator.init(p.wire_hz, 780, srf);
    var rattle = Resonator.init(p.wire_hz * 2.67, 1350, srf);
    const rand = prng.random();
    var p1: f32 = 0;
    var p2: f32 = 0;
    var lp: OnePole = .{};
    var hp: OnePole = .{};
    var mud: OnePole = .{};
    var shade: OnePole = .{};
    const lp_a = cutoffAlpha(p.lp_hz, srf);
    const hp_a = cutoffAlpha(p.hp_hz, srf);
    const mud_a = cutoffAlpha(170.0, srf);
    for (buf, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / srf;
        const tension = 1 + p.snap * expEnv(t, 125);
        const tone = twoToneBody(&p1, &p2, p.tone1_hz * tension, p.tone2_hz * tension, srf, t, p.tone_decay, upper_decay);
        const n = rand.float(f32) * 2.0 - 1.0;
        const flam = if (p.flam_s > 0 and t >= p.flam_s) expEnv(t - p.flam_s, 135) else 0;
        const noise_env = p.snappy * (expEnv(t, p.noise_decay) + 1.35 * flam);
        const noise = hp.hp(lp.lp(n, lp_a), hp_a);
        const gate = std.math.clamp((p.gate_s - t) / 0.012, 0, 1);
        const room = if (p.gate_s > 0) noise * noise_env * (1 - expEnv(t, 80)) * gate else 0;
        const dry_env = if (p.gate_s > 0) noise_env * expEnv(t, 20) else noise_env;
        const dry = noise * dry_env;
        const crack = p.snap * n * (expEnv(t, 310) + 0.6 * flam);
        const direct = if (p.wire_hz > 0) blk: {
            // The wires wake up after the head and rattle hardest on its peaks.
            const pressure = (1 - expEnv(t, 520)) * (0.78 + 0.9 * @abs(tone));
            const buzz = (0.29 * wires.tick(n) + 0.27 * rattle.tick(n)) * dry_env;
            const shell = @sin(tau * p.tone1_hz * 3.51 * t) * expEnv(t, 2.4 * p.tone_decay) + membraneModes(t, p.tone1_hz, p.tone_decay * 0.45);
            break :blk tone * 0.61 + shell * 0.25 + (dry * 0.87 + buzz) * pressure;
        } else tone * 0.58 + dry * 0.78;
        const mix = direct + room * 0.65 + crack;
        // Filter after clipping too, or the crack bypasses the noise band.
        s.* = shade.lp(saturate(mud.hp(mix, mud_a), p.drive), lp_a);
    }
    normalize(buf, 0.95);
    return buf;
}

/// Tunable knobs behind the hihats - see `metalHat`.
pub const HatParams = struct {
    dur_s: f32 = 0.09,
    decay: f32 = 65.0,
    body_hz: f32 = 6500.0,
    air_hz: f32 = 9000.0,
    air_mix: f32 = 0.3,
    /// Scale the oscillator bank so different cymbals do not share one set
    /// of modes. Hardware-specific banks keep 1.0.
    metal_scale: f32 = 1.0,
    /// Low knock from the stand as the two cymbals close.
    foot_hz: f32 = 0,
    /// Pitch of the stick ping above the wash.
    bell_hz: f32 = 0,
    /// Lowest mode of the plate or hollow gourd. Zero leaves the oscillator bank alone.
    plate_hz: f32 = 0,
    /// Higher damping broadens the modes and shortens the ring.
    damping: f32 = 255,
    /// Let the wash build after the stick strike. Zero gives an immediate attack.
    air_bloom_hz: f32 = 0.0,
    /// Bead or jingle impacts per second. Zero leaves a continuous wash.
    collision_hz: f32 = 0.0,
    /// Which cluster of squares the metal is built from - see `MetalSet`.
    partials: MetalSet = .generic,
    /// A separate stick envelope leaves the wash free to swell after impact.
    attack_decay: f32 = 240.0,
    attack_mix: f32 = 0.0,
    /// Mean number of guiro ridges crossed per second. Zero disables scraping.
    ratchet_hz: f32 = 0.0,
};

/// Which six square oscillators the metal cluster runs on. `generic` is this
/// library's own inharmonic set. `tr808` is the drum machine's actual bank,
/// published in the circuit analysis of its cymbal: four hardwired
/// oscillators at 205.3, 304.4, 369.6 and 522.7 Hz plus two factory-trimmed
/// ones at 540 and 800 - the same 540/800 pair the cowbell taps off. The
/// machine's hats, open hat and cymbal are all that one bank through
/// different envelopes and filters, which is why they sound like each other
/// and unlike anything else.
pub const MetalSet = enum { generic, tr808 };

const metal_sets = [_][6]f32{
    .{ 317.0, 465.0, 540.0, 643.0, 791.0, 957.0 },
    .{ 205.3, 304.4, 369.6, 522.7, 540.0, 800.0 },
};

/// Inharmonic metal cluster (six squares) highpassed to keep only the bright
/// odd harmonics, shaped by `p.decay` and trimmed to `p.dur_s`.
fn metalHat(allocator: std.mem.Allocator, sr: u32, p: HatParams) std.mem.Allocator.Error![]f32 {
    const srf: f32 = @floatFromInt(sr);
    const buf = try allocator.alloc(f32, frames(sr, p.dur_s));
    var prng = std.Random.DefaultPrng.init(@intFromFloat(p.air_hz));
    const rand = prng.random();
    const freqs = metal_sets[@intFromEnum(p.partials)];
    var ph = [_]f32{0} ** 6;
    var body_hp: OnePole = .{};
    var body_hp2: OnePole = .{};
    var air_hp: OnePole = .{};
    var hit_hp: OnePole = .{};
    const ratios = [_]f32{ 1, 1.19, 1.47, 1.815, 1.927, 2.26, 2.83, 3.25 };
    var modes: [ratios.len]Resonator = undefined;
    for (&modes, ratios) |*mode, ratio| mode.* = Resonator.init(p.plate_hz * ratio, p.damping * ratio + p.decay, srf);
    var tooth_phase: f32 = 0.0;
    var collision_env: f32 = 0.0;
    const body_a = cutoffAlpha(p.body_hz, srf);
    const air_a = cutoffAlpha(p.air_hz, srf);
    // Smear the square harmonics into bands on sampled-style cymbals.
    // Phase variance per second stays constant across sample rates.
    const intermittent = p.ratchet_hz > 0 or p.collision_hz > 0;
    const diffuse = p.partials == .generic and !intermittent;
    const spread = 0.009 * @sqrt(48000.0 / srf);
    const hit_a = cutoffAlpha(1500.0, srf);
    for (buf, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / srf;
        var cluster: f32 = 0;
        if (!intermittent) {
            inline for (0..6) |k| {
                cluster += square(ph[k]);
                ph[k] += freqs[k] * p.metal_scale / srf;
                if (diffuse) ph[k] += spread * (rand.float(f32) * 2 - 1);
                ph[k] -= @floor(ph[k]);
            }
            cluster /= 6.0;
        }
        const n = rand.float(f32) * 2.0 - 1.0;
        if (p.collision_hz > 0) {
            collision_env *= @exp(-1800.0 / srf);
            if (rand.float(f32) < p.collision_hz / srf) collision_env = 0.35 + rand.float(f32) * 0.65;
        } else if (p.ratchet_hz > 0) {
            // The scraper accelerates and presses harder toward the end of the stroke.
            const progress = t / p.dur_s;
            tooth_phase += p.ratchet_hz * (0.33 + 1.34 * progress) / srf;
            tooth_phase -= @floor(tooth_phase);
            const pressure = (0.31 + progress * progress) * @min(1, (1 - progress) * 7);
            collision_env = pressure * expEnv(tooth_phase, 9.5 - 5.2 * progress);
        } else collision_env = 1;
        const excitation = n * collision_env;
        var metal = body_hp2.hp(body_hp.hp(cluster, body_a), body_a) * 1.35;
        if (p.plate_hz > 0) {
            var ring: f32 = 0;
            for (&modes) |*mode| ring += mode.tick(excitation);
            metal = 0.73 * metal + 0.065 * ring;
        }
        const bloom = if (p.air_bloom_hz > 0) 1 - expEnv(t, p.air_bloom_hz) else 1;
        const air = air_hp.hp(excitation, air_a) * p.air_mix;
        // The stick supplies mids that the cymbal's high-pass removes.
        const hit = hit_hp.hp(cluster + n, hit_a) * expEnv(t, p.attack_decay) * p.attack_mix;
        const foot = if (p.foot_hz > 0) blk: {
            const angle = tau * p.foot_hz * t;
            break :blk 0.107 * (@sin(angle) + 0.42 * @sin(angle * 2.43)) * expEnv(t, @max(60, 2.4 * p.decay));
        } else 0;
        const bell = if (p.bell_hz > 0) blk: {
            const angle = tau * p.bell_hz * t;
            break :blk 0.27 * (@sin(angle) + 0.55 * @sin(angle * 1.67) + 0.38 * @sin(angle * 1.012)) * expEnv(t, p.decay + 8.6);
        } else 0;
        // A loose cymbal blooms behind the stick. The hiss dies before the plate.
        const env = expEnv(t, p.decay);
        s.* = hit + foot + bell + env * bloom * (metal + air * (0.3 + 0.7 * env));
    }
    // Diffusion lowers crest factor. Leave 3 dB more peak headroom to
    // keep the wash balanced against the other pads at existing gains.
    normalize(buf, if (diffuse) 0.60 else 0.85);
    return buf;
}

/// Hand spacing, palm resonance and room tail for `clapGen`.
pub const ClapParams = struct {
    lp_hz: f32 = 3000.0,
    hp_hz: f32 = 1100.0,
    burst_decay: f32 = 220.0,
    /// Span of the group, independent of how quickly each handclap decays.
    spread_s: f32 = 0,
    /// Resonance of the air between cupped palms. Zero leaves the noise band alone.
    palm_hz: f32 = 0,
    seed: u64 = 0x0c1a,
    tail_decay: f32 = 16.0,
    tail_mix: f32 = 0.5,
    dur_s: f32 = 0.32,
};

/// Three staggered strikes and a diffuse noise tail.
fn clapGen(allocator: std.mem.Allocator, sr: u32, p: ClapParams) std.mem.Allocator.Error![]f32 {
    const srf: f32 = @floatFromInt(sr);
    const buf = try allocator.alloc(f32, frames(sr, p.dur_s));
    var prng = std.Random.DefaultPrng.init(p.seed);
    var palm = Resonator.init(p.palm_hz, 565, srf);
    var shade: OnePole = .{};
    const rand = prng.random();
    var lp: OnePole = .{};
    var hp: OnePole = .{};
    const lp_a = cutoffAlpha(p.lp_hz, srf);
    const hp_a = cutoffAlpha(p.hp_hz, srf);
    const burst_offsets = if (p.spread_s > 0)
        [_]f32{ 0, 0.35 * p.spread_s, p.spread_s }
    else
        [_]f32{ 0, 1.65 / p.burst_decay, 3.9 / p.burst_decay };
    for (buf, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / srf;
        const n = rand.float(f32) * 2.0 - 1.0;
        const band = hp.hp(lp.lp(n, lp_a), hp_a);
        var env: f32 = 0;
        inline for (burst_offsets, [_]f32{ 0.86, 0.65, 1 }) |off, strength| {
            if (t >= off) env = @max(env, strength * expEnv(t - off, p.burst_decay));
        }
        const tail = (1 - expEnv(t, 100)) * expEnv(t, p.tail_decay) * p.tail_mix;
        const hollow = if (p.palm_hz > 0) 0.39 * palm.tick(n) else 0;
        const mix = (band + hollow) * env + (band + 0.33 * hollow) * tail;
        s.* = shade.lp(saturate(mix, 2.45), lp_a);
    }
    normalize(buf, 0.92);
    return buf;
}

/// Tunable knobs behind the toms - see `tomGen`.
pub const TomParams = struct {
    freq_start: f32,
    freq_end: f32,
    /// How quickly the head settles, independent of how long it rings.
    pitch_decay: f32 = 34,
    dur_s: f32,
    body_decay: f32 = 6.0,
    attack_decay: f32 = 120.0,
    drive: f32 = 1.6,
    attack_mix: f32 = 0.12,
    upper_mix: f32 = 0,
    /// A fixed shell mode modulates the moving pitch of electronic toms.
    fm: f32 = 0,
    seed: u64,
};

fn membraneModes(t: f32, hz: f32, decay: f32) f32 {
    const angle = tau * hz * t;
    return (0.54 * @sin(angle * 2.14) + 0.37 * @sin(angle * 2.65)) * expEnv(t, 4.5 * decay);
}

/// Pitch-swept tom with a noise attack and saturated body.
fn tomGen(allocator: std.mem.Allocator, sr: u32, p: TomParams) std.mem.Allocator.Error![]f32 {
    const srf: f32 = @floatFromInt(sr);
    const buf = try allocator.alloc(f32, frames(sr, p.dur_s));
    var prng = std.Random.DefaultPrng.init(p.seed);
    const rand = prng.random();
    var stick = Resonator.init(p.freq_end * 7.65, 395, srf);
    var phase: f32 = 0;
    for (buf, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / srf;
        const freq = p.freq_end + (p.freq_start - p.freq_end) * expEnv(t, p.pitch_decay);
        const upper = if (p.upper_mix == 0) 0 else p.upper_mix * (@sin(tau * 1.59 * p.freq_end * t) * expEnv(t, 2.2 * p.body_decay) + membraneModes(t, p.freq_end, p.body_decay));
        const env = expEnv(t, p.body_decay);
        // A rising screech bends both oscillators. A drum keeps its shell pitch.
        const mod_phase = if (p.freq_start < p.freq_end) 2 * phase else 2.37 * p.freq_end * t;
        const mod = if (p.fm > 0) p.fm * @sin(tau * mod_phase) * env else 0;
        const body = @sin(tau * phase + mod) * env + upper;
        phase += freq / srf;
        if (phase >= 1.0) phase -= 1.0;
        const n = rand.float(f32) * 2 - 1;
        const knock = if (p.upper_mix > 0) p.upper_mix * 0.35 * (n + stick.tick(n)) * expEnv(t, p.attack_decay * 0.32) else 0;
        const attack = n * expEnv(t, p.attack_decay) * p.attack_mix + knock;
        s.* = saturate(body, p.drive) * 0.9 + attack;
    }
    normalize(buf, 0.95);
    return buf;
}

/// Tuned hand drums, bells and blocks on the percussion pads.
pub const PercParams = struct {
    tone1_hz: f32,
    tone2_hz: f32,
    body_decay: f32 = 30.0,
    slap_decay: f32 = 220.0,
    slap_mix: f32 = 0.4,
    skin: f32 = 0,
    /// A ringing shell under a stretched head, as on a timbale.
    metal: f32 = 0,
    /// The upper partial's decay as a multiple of `body_decay`. A struck
    /// membrane's (1,1) mode is damped harder than its fundamental and dies
    /// first; 1.0 is the old behaviour, where both rang equally.
    tone2_decay_mul: f32 = 1.0,
    drive: f32 = 1.6,
    dur_s: f32 = 0.16,
    seed: u64,
};

/// A short slap excites the upper modes before the open tone rings out.
fn percGen(allocator: std.mem.Allocator, sr: u32, p: PercParams) std.mem.Allocator.Error![]f32 {
    const srf: f32 = @floatFromInt(sr);
    const buf = try allocator.alloc(f32, frames(sr, p.dur_s));
    var prng = std.Random.DefaultPrng.init(p.seed);
    const rand = prng.random();
    var p1: f32 = 0;
    var p2: f32 = 0;
    var hp: OnePole = .{};
    const hp_a = cutoffAlpha(2200.0, srf);
    var contact = Resonator.init(5.41 * p.tone1_hz, 410, srf);
    for (buf, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / srf;
        // The hand briefly tightens the skin. The shell's tuning stays put.
        const tension = 1 + 0.118 * p.skin * expEnv(t, 94);
        const body = twoToneBody(&p1, &p2, p.tone1_hz * tension, p.tone2_hz * tension, srf, t, p.body_decay, p.body_decay * p.tone2_decay_mul);
        const n = rand.float(f32) * 2 - 1;
        const palm = p.skin * contact.tick(n) * expEnv(t, p.slap_decay * 0.47);
        const slap = (hp.hp(n, hp_a) * expEnv(t, p.slap_decay) + palm) * p.slap_mix;
        const skin = if (p.skin == 0) 0 else p.skin * membraneModes(t, p.tone1_hz, p.body_decay);
        const ring = if (p.metal > 0) p.metal * metalModes(t, p.tone1_hz, p.body_decay) else 0;
        s.* = saturate(body + skin + ring + slap, p.drive);
    }
    normalize(buf, 0.93);
    return buf;
}

/// Contact noise and freely ringing modes of a struck rim, stick or bell.
pub const RimParams = struct {
    tr808_bell: bool = false,
    tone1_hz: f32 = 1720.0,
    tone2_hz: f32 = 1130.0,
    tone_decay: f32 = 150.0,
    /// As `PercParams.tone2_decay_mul` - a struck bar's upper mode dies first
    /// too, and by more, since it is nearly three times the frequency.
    tone2_decay_mul: f32 = 1.0,
    click_decay: f32 = 320.0,
    click_mix: f32 = 0.5,
    /// Delay to a softer second contact as a stick bounces off the rim.
    rebound_s: f32 = 0,
    metal: f32 = 0,
    drive: f32 = 1.8,
    dur_s: f32 = 0.08,
};

/// Same two oscillators and resonant band as the phonk-cowbell synth patch.
/// A fast accent over the ringing pair replaces the rim's noise click.
fn analogBell(buf: []f32, sr: f32, p: RimParams) void {
    // Constant-peak bandpass, Q 4.82. Keep the centre below Nyquist.
    const omega = tau * @min(881.0 / sr, 0.45);
    const alpha = @sin(omega) / (2 * 4.82);
    const b = alpha / (1 + alpha);
    const a1 = -2 * @cos(omega) / (1 + alpha);
    const a2 = (1 - alpha) / (1 + alpha);
    var z1: f32 = 0;
    var z2: f32 = 0;
    for (buf, 0..) |*sample, i| {
        const t = @as(f32, @floatFromInt(i)) / sr;
        const pair = square(t * p.tone1_hz) + square(t * p.tone2_hz);
        const x = pair * (expEnv(t, p.tone_decay) + expEnv(t, p.click_decay));
        const y = b * x + z1;
        z1 = z2 - a1 * y;
        z2 = -b * x - a2 * y;
        sample.* = saturate(y, p.drive);
    }
}

/// Close modes beat against each other while the higher partials die away.
fn metalModes(t: f32, hz: f32, decay: f32) f32 {
    const angle = tau * hz * t;
    const strike = 2.65 * expEnv(t, 6 * decay) * @sin(angle * 1.71);
    const ring = 0.22 * @sin(angle * 1.017) + 0.52 * @sin(angle * 2.37 + strike);
    const edge = 0.31 * @sin(angle * 3.91) + 0.29 * @sin(angle * 5.16);
    return ring * expEnv(t, 1.42 * decay) + edge * expEnv(t, 3.2 * decay);
}

fn rimGen(allocator: std.mem.Allocator, sr: u32, p: RimParams) std.mem.Allocator.Error![]f32 {
    const srf: f32 = @floatFromInt(sr);
    const buf = try allocator.alloc(f32, frames(sr, p.dur_s));
    if (p.tr808_bell) {
        analogBell(buf, srf, p);
        normalize(buf, 0.9);
        return buf;
    }
    var contact = Resonator.init(p.tone2_hz * 1.47, 745, srf);
    var prng = std.Random.DefaultPrng.init(@intFromFloat(p.tone1_hz));
    const rand = prng.random();
    var p1: f32 = 0;
    var p2: f32 = 0;
    for (buf, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / srf;
        const tone = twoToneBody(&p1, &p2, p.tone1_hz, p.tone2_hz, srf, t, p.tone_decay, p.tone_decay * p.tone2_decay_mul);
        const n = rand.float(f32) * 2 - 1;
        const rebound = if (p.rebound_s > 0 and t >= p.rebound_s) 0.47 * expEnv(t - p.rebound_s, p.click_decay) else 0;
        const click = (0.64 * n + 0.81 * contact.tick(n)) * (expEnv(t, p.click_decay) + rebound) * p.click_mix;
        const ring = if (p.metal > 0) p.metal * metalModes(t, p.tone1_hz, p.tone_decay) else 0;
        s.* = saturate(tone + click + ring, p.drive);
    }
    normalize(buf, 0.9);
    return buf;
}

/// Short house minor seventh. The bright attack gives way to a detuned octave.
fn chordStab(allocator: std.mem.Allocator, sr: u32, root: f32) std.mem.Allocator.Error![]f32 {
    const buf = try allocator.alloc(f32, frames(sr, 0.41));
    for (buf, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(sr));
        const edge = expEnv(t, 16);
        var chord: f32 = 0;
        for ([_]f32{ 1, 1.18921, 1.49831, 1.78180 }) |ratio| {
            const a = tau * root * ratio * t;
            chord += @sin(a + (0.18 + 1.6 * edge) * @sin(2 * a)) + 0.62 * @sin(a * 2.009 + edge * @sin(a * 4.018));
        }
        const env = (1 - expEnv(t, 735)) * expEnv(@max(0, t - 0.041), 14);
        s.* = saturate(chord, 0.56) * env;
    }
    normalize(buf, 0.9);
    return buf;
}

// ---------------------------------------------------------------------------
// Chip voice
//
// The generators above model drums: a struck body, a shell, a metal cluster.
// A chip has none of that. A 2A03 has three things a drum can be made of - a
// pulse channel with four duty cycles, a 4-bit stepped triangle, and a noise
// channel that is a shift register clocked at one of sixteen fixed rates -
// and every level it emits is one of sixteen. Rendering chip drums through
// the analog generators gets the rhythm right and the sound wrong, because
// the sound IS the quantisation: sixteen noise colours instead of a filter
// sweep, sixteen volume steps instead of a smooth decay, a pitch that can
// only land on the timer values the chip can count to.

/// The noise channel's sixteen timer periods in CPU cycles (NTSC). There is
/// no continuous control here: these are the only sixteen noise colours the
/// chip can make, which is why every chip hat and snare sounds related.
const nes_noise_periods = [16]f32{ 4, 8, 16, 32, 64, 96, 128, 160, 202, 254, 380, 508, 762, 1016, 2034, 4068 };
const nes_cpu_hz: f32 = 1_789_773.0;
/// The APU's envelope/sweep units are clocked by the frame counter, not by
/// the sample: volume steps at 240 Hz and pitch at 120 Hz, which is what
/// makes a chip decay audibly staircase rather than glide.
const nes_env_hz: f32 = 240.0;
const nes_sweep_hz: f32 = 120.0;

/// The noise channel's 15-bit shift register. Feedback is bit 0 XOR bit 1,
/// or bit 0 XOR bit 6 in short mode - which shortens the sequence from 32767
/// steps to 93 and turns hiss into a pitched metallic rattle. That short mode
/// is where a chip snare's buzz comes from.
const Lfsr = struct {
    reg: u16 = 1,
    short: bool = false,

    fn next(self: *Lfsr) f32 {
        const tap: u16 = if (self.short) (self.reg >> 6) & 1 else (self.reg >> 1) & 1;
        const fb: u16 = (self.reg & 1) ^ tap;
        self.reg = ((self.reg >> 1) | (fb << 14)) & 0x7FFF;
        // The channel is silent while bit 0 is set and at full level when it
        // is clear - a two-level output, not a noise floor.
        return if (self.reg & 1 == 0) 1.0 else -1.0;
    }
};

/// Snap a frequency to what the chip's 11-bit timer can actually count.
/// `divider` is 16 for the pulse channels and 32 for the triangle. High notes
/// land visibly off-pitch this way, which is a chip's own out-of-tuneness and
/// not an error to correct.
fn nesTimerFreq(hz: f32, divider: f32) f32 {
    const period = std.math.clamp(@round(nes_cpu_hz / (divider * @max(hz, 1.0)) - 1.0), 8.0, 2047.0);
    return nes_cpu_hz / (divider * (period + 1.0));
}

pub const ChipSource = enum { noise, pulse, triangle };

/// Tunable knobs behind `chipGen`. One generator covers every pad because
/// the chip does: a drum is a channel, an envelope and a duration.
pub const ChipParams = struct {
    source: ChipSource = .noise,
    /// Index into `nes_noise_periods`: 0 is the brightest hiss, 15 a slow
    /// crackle. Swept linearly to `noise_index_end` across the hit, which is
    /// the tracker's pitch macro on the noise channel.
    noise_index: u8 = 0,
    noise_index_end: ?u8 = null,
    /// 93-step register instead of 32767: buzz instead of hiss.
    short: bool = false,
    /// `pulse`/`triangle` only: pitch falls from `freq_start` toward
    /// `freq_end`, exponentially at `pitch_decay`.
    freq_start: f32 = 220.0,
    freq_end: f32 = 110.0,
    pitch_decay: f32 = 60.0,
    /// Pulse duty. The chip offers 0.125, 0.25, 0.5 and 0.75 - nothing else.
    duty: f32 = 0.5,
    /// Noise struck together with a tone pad, which on hardware means a
    /// second channel triggered on the same row. This is how a tracker gets
    /// an attack onto a triangle kick.
    noise_mix: f32 = 0.0,
    /// That second channel's own decay. It is a different channel with a
    /// different envelope, so it dies while the tone is still ringing -
    /// which is what makes the noise read as the attack of the drum rather
    /// than as hiss laid over it.
    noise_decay: f32 = 300.0,
    /// Volume envelope decay rate, before the 240 Hz staircase.
    decay: f32 = 60.0,
    /// Retriggers of the whole envelope, `burst_gap_s` apart - a chip clap is
    /// the same noise hit written three rows in a row.
    bursts: u8 = 1,
    burst_gap_s: f32 = 0.012,
    dur_s: f32 = 0.1,
    /// Shift-register start state. Hardware resets to 1; varying it is how
    /// two noise pads avoid being the same sequence twice.
    seed: u16 = 1,
};

fn chipGen(allocator: std.mem.Allocator, sr: u32, p: ChipParams) std.mem.Allocator.Error![]f32 {
    const srf: f32 = @floatFromInt(sr);
    const buf = try allocator.alloc(f32, frames(sr, p.dur_s));
    var noise: Lfsr = .{ .reg = if (p.seed & 0x7FFF == 0) 1 else p.seed & 0x7FFF, .short = p.short };
    var noise_phase: f32 = 0.0;
    var noise_level: f32 = 1.0;
    var tone_phase: f32 = 0.0;
    const idx_start: f32 = @floatFromInt(@min(p.noise_index, 15));
    const idx_end: f32 = @floatFromInt(@min(p.noise_index_end orelse p.noise_index, 15));

    for (buf, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / srf;
        const norm = std.math.clamp(t / p.dur_s, 0.0, 1.0);
        // Envelope: held for a whole 240 Hz frame, then rounded to one of the
        // sixteen levels the DAC has.
        const t_env = @floor(t * nes_env_hz) / nes_env_hz;
        var env: f32 = 0.0;
        for (0..@max(p.bursts, 1)) |b| {
            const tb = t_env - @as(f32, @floatFromInt(b)) * p.burst_gap_s;
            if (tb >= 0.0) env = @max(env, expEnv(tb, p.decay));
        }
        env = @floor(env * 15.0) / 15.0;

        // Noise runs for every pad: on its own for the hats and snares, and
        // under the tone pads as the second channel.
        const idx = std.math.clamp(@round(idx_start + (idx_end - idx_start) * norm), 0.0, 15.0);
        const noise_hz = nes_cpu_hz / nes_noise_periods[@intFromFloat(idx)];
        noise_phase += noise_hz / srf;
        while (noise_phase >= 1.0) {
            noise_level = noise.next();
            noise_phase -= 1.0;
        }

        const tone: f32 = switch (p.source) {
            .noise => 0.0,
            .pulse, .triangle => blk: {
                // Pitch is reloaded by the sweep unit, so it steps at 120 Hz
                // and lands only on a timer value the chip can hold.
                const t_sweep = @floor(t * nes_sweep_hz) / nes_sweep_hz;
                const target = p.freq_end + (p.freq_start - p.freq_end) * expEnv(t_sweep, p.pitch_decay);
                const divider: f32 = if (p.source == .pulse) 16.0 else 32.0;
                const hz = nesTimerFreq(target, divider);
                tone_phase += hz / srf;
                tone_phase -= @floor(tone_phase);
                // Centre narrow pulses without smoothing their two DAC levels.
                if (p.source == .pulse) break :blk if (tone_phase < p.duty) 1 - p.duty else -p.duty;
                // 32-step triangle, 4 bits deep: the staircase is audible and
                // is most of why a chip triangle bass reads as a chip.
                const step: f32 = @floor(tone_phase * 32.0);
                const level = if (step < 16.0) 15.0 - step else step - 16.0;
                break :blk level / 7.5 - 1.0;
            },
        };

        s.* = switch (p.source) {
            .noise => noise_level * env,
            else => blk: {
                const ne = @floor(expEnv(t_env, p.noise_decay) * 15.0) / 15.0;
                break :blk tone * env * (1.0 - p.noise_mix) + noise_level * ne * p.noise_mix;
            },
        };
    }
    normalize(buf, 0.95);
    return buf;
}

// ---------------------------------------------------------------------------
// Kit variants - alternate flavours of the same 16 drums, selectable at
// runtime via `:drum-kit <name>` (see tui/commands.zig). Unlike `kit` above,
// these are never rendered to WAV or embedded: picking one calls the
// generators directly into the DrumMachine's pads, so extra kits cost zero
// shipped bytes - just the parameter tables below.

// zig fmt: on

/// Sampler-side shaping applied to a slot on load, on top of its generator's
/// audio - transpose, region trim, duration and tone tilt, all plain `Pad`
/// params (see dsp/pad.zig). Every field's default is "untouched".
pub const Tune = struct {
    /// Playback transpose in semitones (`Pad.pitch_semitones`).
    pitch: f32 = 0.0,
    /// Region end as a fraction of the clip (`Pad.end_norm`) - the knob that
    /// turns a full-length hit into a tight one.
    end: f32 = 1.0,
    /// Duration multiplier (`Pad.stretch_ratio`), independent of `pitch`.
    stretch: f32 = 1.0,
    /// Bipolar tone tilt (`Pad.filter`): negative darkens, positive thins.
    filter: f32 = 0.0,
};

/// Keep sampler controls consistent with saved projects.
const alt_kick: Tune = .{ .pitch = 3.0, .end = 0.6, .filter = 0.12 };
const alt_snare: Tune = .{ .pitch = -2.5, .end = 0.5, .filter = -0.16 };
const alt_hat: Tune = .{ .pitch = 5.0, .end = 0.55, .filter = 0.25 };
/// Generate the full wash. Time stretching splices broadband noise audibly.
const alt_crash: Tune = .{ .pitch = -2.0, .filter = 0.12 };
const alt_stick: Tune = .{ .pitch = 7.0, .end = 0.35, .filter = 0.3 };

/// One pad slot in a runtime kit variant: display name, generator, default
/// mixer gain and pad tuning - the same shape as `PadDef` minus the WAV
/// filename (these are never written to disk). A null `gen` is an empty slot:
/// the "init" kit's blank slate, loaded as a silent pad rather than generated
/// audio.
/// Which shared generator a `VariantSlot` dispatches to - replaces a bare
/// function pointer so a slot's params can be a plain data literal instead
/// of a one-line wrapper function per flavor (there were ~130 of those:
/// `kickAnalog`, `snareAnalog`, ... one per generator per kit).
pub const GenKind = enum { kick, snare, hat, clap, tom, perc, rim, chip, stab };

pub const Params = union(GenKind) {
    kick: KickParams,
    snare: SnareParams,
    hat: HatParams,
    clap: ClapParams,
    tom: TomParams,
    perc: PercParams,
    rim: RimParams,
    chip: ChipParams,
    stab: f32, // chord root in Hz
};

/// Ramp the last few milliseconds to zero. Every generator ends its buffer
/// at `dur_s` whether or not the sound has finished, and a lot of them were
/// still 20 dB under their own peak when the buffer ran out - which is a step
/// discontinuity, i.e. a click, on a pad that is supposed to be a decaying
/// drum. Five milliseconds is short enough to leave the tail audible and long
/// enough to remove the edge.
fn fadeOut(buf: []f32, sr: u32) void {
    const n = @min(buf.len, @as(usize, @intFromFloat(0.005 * @as(f32, @floatFromInt(sr)))));
    if (n == 0) return;
    const tail = buf[buf.len - n ..];
    for (tail, 0..) |*s, i| {
        const g = 1.0 - @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(n));
        s.* *= g;
    }
}

/// Dispatch a slot's `(kind, params)` to the generator it names. The
/// per-kind `Params` payload is exactly what each wrapper used to close
/// over, now a data literal in `variants` instead of a function body.
pub fn genSlot(kind: GenKind, params: Params, allocator: std.mem.Allocator, sr: u32) std.mem.Allocator.Error![]f32 {
    const buf = try genRaw(kind, params, allocator, sr);
    fadeOut(buf, sr);
    return buf;
}

fn genRaw(kind: GenKind, params: Params, allocator: std.mem.Allocator, sr: u32) std.mem.Allocator.Error![]f32 {
    return switch (kind) {
        .kick => kickGen(allocator, sr, params.kick),
        .snare => snareGen(allocator, sr, params.snare),
        .hat => metalHat(allocator, sr, params.hat),
        .clap => clapGen(allocator, sr, params.clap),
        .tom => tomGen(allocator, sr, params.tom),
        .perc => percGen(allocator, sr, params.perc),
        .rim => rimGen(allocator, sr, params.rim),
        .chip => chipGen(allocator, sr, params.chip),
        .stab => chordStab(allocator, sr, params.stab),
    };
}

pub const VariantSlot = struct {
    name: []const u8 = "",
    /// Null is an empty slot (the "init" kit's blank slate, loaded as a
    /// silent pad rather than generated audio) - `params` is meaningless
    /// without a `kind` to interpret it.
    kind: ?GenKind = null,
    params: Params = undefined,
    /// Leave room for layered hits at full velocity. Saved pad gains override this.
    gain: f32 = 1.0,
    tune: Tune = .{},
};

/// Standard kits pair kicks, snares and closed hats, followed by open hat,
/// crash, clap, rim, stick, two toms, two percussion accents and a signature
/// sound. The percussion kit dedicates all 16 pads to its own instruments.
pub const KitVariant = struct {
    name: []const u8,
    /// Sound character, not genre - mirrors `synth_presets.Preset.category`.
    category: []const u8,
    /// First tag is always "wstudio"; the rest are genre associations.
    tags: []const []const u8,
    pads: [16]VariantSlot,
    room: f32 = 0,
    lowpass_hz: f32 = 0,

    pub fn render(self: *const KitVariant, kind: GenKind, params: Params, allocator: std.mem.Allocator, sr: u32) ![]f32 {
        if (self.room == 0 and self.lowpass_hz == 0) return genSlot(kind, params, allocator, sr);
        const buf = try genRaw(kind, params, allocator, sr);
        var peak: f32 = 0;
        for (buf) |x| peak = @max(peak, @abs(x));
        // Walk backwards so each tap only echoes once.
        if (self.room > 0) {
            for ([_]f32{ 0.0043, 0.0071, 0.0117, 0.0169, 0.0231 }, [_]f32{ 1, -0.83, 0.72, 0.58, -0.38 }) |time, level| {
                const delay = frames(sr, time);
                var i = buf.len;
                while (i > delay) {
                    i -= 1;
                    buf[i] += buf[i - delay] * level * self.room;
                }
            }
        }
        if (self.lowpass_hz > 0) {
            var lp: OnePole = .{};
            const alpha = cutoffAlpha(self.lowpass_hz, @floatFromInt(sr));
            for (buf) |*x| x.* = lp.lp(x.*, alpha);
        }
        normalize(buf, peak);
        fadeOut(buf, sr);
        return buf;
    }
};

pub const variants = [_]KitVariant{
    // Blank slate - every pad empty, nothing to unlearn before loading your
    // own samples. What a fresh drum machine starts on, mirroring the synth's
    // own "init" preset (see dsp/synth_presets.zig).
    .{ .name = "init", .category = "utility", .tags = &.{"wstudio"}, .pads = [_]VariantSlot{.{}} ** 16 },
    // The tight house backbeat leaves the brighter kick, gated snare and stab for eurobeat.
    .{
        .name = "digital",
        .category = "digital",
        .lowpass_hz = 14_000,
        .tags = &.{ "wstudio", "house", "eurobeat", "dance" },
        .pads = .{
            .{ .name = "kick", .kind = .kick, .params = .{ .kick = .{
                .freq_end = 51,
                .freq_start_add = 123,
                .pitch_decay = 63,
                .punch_hz = 462,
                .body_decay = 11,
                .click_decay = 260,
                .click_freq = 2150,
                .click_mix = 0.58,
                .drive = 2.91,
                .dur_s = 0.46,
            } }, .gain = 0.368 },
            .{ .name = "kick-2", .kind = .kick, .params = .{ .kick = .{
                .freq_end = 63,
                .freq_start_add = 170,
                .pitch_decay = 94,
                .punch_hz = 940,
                .body_decay = 20.5,
                .click_decay = 169,
                .click_freq = 3420,
                .click_mix = 0.92,
                .drive = 3.78,
                .dur_s = 0.24,
            } }, .gain = 0.411 },
            .{ .name = "snare", .kind = .snare, .params = .{ .snare = .{
                .snap = 0.68,
                .tone1_hz = 172,
                .tone2_hz = 319,
                .tone_decay = 21,
                .noise_decay = 37,
                .snappy = 0.89,
                .drive = 2.5,
                .lp_hz = 9620,
                .hp_hz = 1200,
            } }, .gain = 0.4 },
            .{ .name = "snare-2", .kind = .snare, .params = .{ .snare = .{
                .seed = 0x51a3,
                .wire_hz = 1630,
                .snap = 0.34,
                .tone1_hz = 238,
                .tone2_hz = 376,
                .tone_decay = 23,
                .noise_decay = 5.8,
                .snappy = 1.09,
                .gate_s = 0.167,
                .flam_s = 0.014,
                .drive = 1.82,
                .dur_s = 0.31,
                .lp_hz = 8100,
                .hp_hz = 1340,
            } }, .gain = 0.317 },
            .{ .name = "hihat", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.097, .decay = 55, .body_hz = 4680, .air_hz = 8600, .air_mix = 0.33, .metal_scale = 0.96, .plate_hz = 3370, .damping = 215, .foot_hz = 291, .attack_decay = 370, .attack_mix = 0.17 } }, .gain = 0.35 },
            .{ .name = "hat-2", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.097, .decay = 78, .body_hz = 7500, .air_hz = 9510, .air_mix = 0.29, .metal_scale = 1.4, .plate_hz = 4640, .damping = 360, .attack_mix = 0.115 } }, .gain = 0.405 },
            // Let the sampled-style crash swell behind the stick.
            .{ .name = "open", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.386, .decay = 12.8, .body_hz = 4200, .air_hz = 8480, .air_mix = 0.34, .metal_scale = 0.93, .plate_hz = 2470, .damping = 137, .air_bloom_hz = 160, .attack_decay = 305, .attack_mix = 0.22 } }, .gain = 0.309 },
            .{ .name = "crash", .kind = .hat, .params = .{ .hat = .{ .dur_s = 1.62, .decay = 2.84, .air_hz = 11850, .air_mix = 0.68, .metal_scale = 1.16, .plate_hz = 2460, .damping = 149, .air_bloom_hz = 24, .attack_decay = 180, .attack_mix = 0.702 } }, .gain = 0.361, .tune = alt_crash },
            .{ .name = "clap", .kind = .clap, .params = .{ .clap = .{ .spread_s = 0.031, .palm_hz = 1080, .lp_hz = 4450, .hp_hz = 890, .burst_decay = 303, .tail_decay = 15.3, .tail_mix = 1.04, .dur_s = 0.39 } }, .gain = 0.366 },
            .{ .name = "rim", .kind = .rim, .params = .{ .rim = .{ .tone1_hz = 272, .tone2_hz = 772, .tone_decay = 87, .tone2_decay_mul = 1.37, .click_decay = 297, .click_mix = 0.51, .metal = 0.16, .drive = 2.44, .dur_s = 0.081 } }, .gain = 0.368 },
            .{ .name = "stick", .kind = .rim, .params = .{ .rim = .{ .tone1_hz = 1520, .tone2_hz = 2850, .tone_decay = 111, .tone2_decay_mul = 2.24, .click_decay = 173, .click_mix = 0.76, .drive = 1.93, .dur_s = 0.129 } }, .gain = 0.366, .tune = alt_stick },
            .{ .name = "tom-1", .kind = .tom, .params = .{ .tom = .{ .freq_start = 253, .freq_end = 145, .pitch_decay = 63, .dur_s = 0.456, .body_decay = 12.3, .attack_decay = 145, .drive = 2.1, .attack_mix = 0.44, .upper_mix = 0.23, .fm = 0.22, .seed = 0x701 } }, .gain = 0.347 },
            .{ .name = "tom-2", .kind = .tom, .params = .{ .tom = .{ .freq_start = 157, .freq_end = 78, .pitch_decay = 39, .dur_s = 0.63, .body_decay = 8.6, .attack_decay = 136, .drive = 1.94, .attack_mix = 0.325, .upper_mix = 0.12, .fm = 0.09, .seed = 0x702 } }, .gain = 0.304 },
            .{ .name = "perc-hi", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 743, .tone2_hz = 1884, .body_decay = 24, .tone2_decay_mul = 1.79, .slap_decay = 281, .slap_mix = 0.52, .metal = 0.6, .drive = 1.93, .dur_s = 0.265, .seed = 0x703 } }, .gain = 0.308 },
            .{ .name = "perc-lo", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 369, .tone2_hz = 970, .body_decay = 26, .tone2_decay_mul = 2.14, .slap_decay = 156, .slap_mix = 0.79, .skin = 0.25, .metal = 0.35, .drive = 2.27, .dur_s = 0.235, .seed = 0x704 } }, .gain = 0.345 },
            .{ .name = "stab", .kind = .stab, .params = .{ .stab = 220 }, .gain = 0.255 },
        },
    },
    .{
        .name = "analog",
        .category = "analog",
        .tags = &.{ "wstudio", "techno" },
        .lowpass_hz = 12000,
        .pads = .{
            .{ .name = "kick", .kind = .kick, .params = .{ .kick = .{
                .freq_end = 45.0,
                .freq_start_add = 74,
                .pitch_decay = 39,
                .body_decay = 7.1,
                .click_decay = 380.0,
                .click_freq = 1630,
                .click_mix = 0.21,
                .drive = 2.52,
                .dur_s = 0.72,
            } }, .gain = 0.318 },
            .{ .name = "kick-2", .kind = .kick, .params = .{ .kick = .{
                .freq_end = 49,
                .freq_start_add = 144,
                .pitch_decay = 76,
                .punch_hz = 164,
                .body_decay = 17,
                .click_decay = 193,
                .click_freq = 1750,
                .click_mix = 0.61,
                .drive = 5.1,
                .dur_s = 0.39,
            } }, .gain = 0.38, .tune = alt_kick },
            // Both machine snares keep their two oscillators an octave apart.
            .{ .name = "snare", .kind = .snare, .params = .{ .snare = .{
                .snap = 0.0,
                .tone1_hz = 150.0,
                .tone2_hz = 300.0,
                .tone_decay = 15,
                .noise_decay = 27,
                .snappy = 0.93,
                .drive = 1.38,
                .dur_s = 0.36,
                .lp_hz = 9980,
                .hp_hz = 1610,
            } }, .gain = 0.412 },
            .{ .name = "snare-2", .kind = .snare, .params = .{ .snare = .{
                .seed = 0x712,
                .snap = 0.19,
                .tone1_hz = 236,
                .tone2_hz = 472,
                .tone_decay = 39,
                .noise_decay = 18,
                .snappy = 1.88,
                .drive = 1.83,
                .dur_s = 0.47,
                .lp_hz = 13800,
                .hp_hz = 2690,
            } }, .gain = 0.382, .tune = alt_snare },
            // This kit is the machine whose bank is published, so its metal runs
            // on the real one: the hats, the open hat and the cymbal are all the
            // same six squares, which is why on the hardware they sound like
            // relatives of each other and of the cowbell.
            .{ .name = "hihat", .kind = .hat, .params = .{ .hat = .{ .partials = .tr808, .dur_s = 0.14, .decay = 42, .body_hz = 6840, .air_hz = 8430, .air_mix = 0.22, .attack_decay = 273, .attack_mix = 0.146 } }, .gain = 0.427 },
            .{ .name = "hat-2", .kind = .hat, .params = .{ .hat = .{ .partials = .tr808, .dur_s = 0.392, .decay = 23, .body_hz = 5060, .air_hz = 8770, .air_mix = 0.23, .air_bloom_hz = 130, .attack_decay = 237, .attack_mix = 0.14 } }, .gain = 0.277, .tune = alt_hat },
            .{ .name = "open", .kind = .hat, .params = .{ .hat = .{ .partials = .tr808, .dur_s = 0.719, .decay = 6.3, .body_hz = 6250, .air_hz = 11240, .air_mix = 0.33, .air_bloom_hz = 161, .attack_decay = 135, .attack_mix = 0.138 } }, .gain = 0.285 },
            .{ .name = "crash", .kind = .hat, .params = .{ .hat = .{ .partials = .tr808, .dur_s = 1.13, .decay = 3.63, .body_hz = 3930, .air_hz = 8100, .air_mix = 0.26, .air_bloom_hz = 27, .attack_decay = 221, .attack_mix = 0.53 } }, .gain = 0.39, .tune = alt_crash },
            .{ .name = "clap", .kind = .clap, .params = .{ .clap = .{
                .spread_s = 0.025,
                .palm_hz = 1390,
                .seed = 0x717,
                .lp_hz = 6330,
                .hp_hz = 1470,
                .burst_decay = 390,
                .tail_decay = 10.9,
                .tail_mix = 1.15,
                .dur_s = 0.51,
            } }, .gain = 0.317 },
            .{ .name = "rim", .kind = .rim, .params = .{ .rim = .{
                .tone1_hz = 516,
                .tone2_hz = 791,
                .tone_decay = 66,
                .tone2_decay_mul = 1.22,
                .click_decay = 238,
                .click_mix = 0.65,
                .drive = 1.52,
                .dur_s = 0.083,
            } }, .gain = 0.392 },
            .{ .name = "stick", .kind = .rim, .params = .{ .rim = .{
                .tone1_hz = 1250,
                .tone2_hz = 1870,
                .tone_decay = 89,
                .tone2_decay_mul = 1.51,
                .click_decay = 315,
                .click_mix = 0.47,
                .drive = 1.86,
                .dur_s = 0.155,
            } }, .gain = 0.391, .tune = alt_stick },
            .{ .name = "tom-1", .kind = .tom, .params = .{ .tom = .{
                .freq_start = 183,
                .freq_end = 144,
                .pitch_decay = 38,
                .dur_s = 0.72,
                .body_decay = 7.1,
                .attack_decay = 148,
                .drive = 1.44,
                .attack_mix = 0.13,
                .upper_mix = 0.15,
                .seed = 0x711,
            } }, .gain = 0.273 },
            .{ .name = "tom-2", .kind = .tom, .params = .{ .tom = .{
                .freq_start = 111,
                .freq_end = 82,
                .pitch_decay = 29,
                .dur_s = 1.02,
                .body_decay = 5.8,
                .attack_decay = 118,
                .drive = 1.76,
                .attack_mix = 0.14,
                .seed = 0x712,
            } }, .gain = 0.248 },
            .{ .name = "perc-hi", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 392, .tone2_hz = 624, .body_decay = 42, .tone2_decay_mul = 3.8, .slap_decay = 297, .slap_mix = 0.51, .skin = 0.09, .drive = 1.55, .dur_s = 0.16, .seed = 0x713 } }, .gain = 0.4 },
            .{ .name = "perc-lo", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 209, .tone2_hz = 333, .body_decay = 11.4, .tone2_decay_mul = 3.12, .slap_decay = 231, .slap_mix = 0.42, .skin = 0.17, .drive = 1.65, .dur_s = 0.49, .seed = 0x714 } }, .gain = 0.304 },
            // The drum machine cowbell is two square oscillators at 540 and 800 Hz
            // - 681 cents, a fifth flattened by 19 - and it is the beating of that
            // not-quite-interval that reads as metal. This pair was 560/845, which
            // is 721 cents: neither the machine's interval nor the acoustic
            // cowbell's 1:1.44 that the percussion kit uses.
            .{ .name = "cowbell", .kind = .rim, .params = .{ .rim = .{ .tr808_bell = true, .tone1_hz = 540.0, .tone2_hz = 800.0, .tone_decay = 13.7, .click_decay = 137, .drive = 0.85, .dur_s = 0.42 } }, .gain = 0.253 },
        },
    },
    .{
        .name = "acoustic",
        .category = "acoustic",
        .tags = &.{ "wstudio", "rock" },
        .room = 0.155,
        .lowpass_hz = 14500,
        .pads = .{
            .{ .name = "kick", .kind = .kick, .params = .{ .kick = .{
                .shell = 0.39,
                .freq_end = 56,
                .freq_start_add = 61,
                .pitch_decay = 61,
                .body_decay = 12.7,
                .click_decay = 155,
                .click_freq = 1190,
                .click_mix = 0.52,
                .drive = 1.48,
                .dur_s = 0.51,
            } }, .gain = 0.414 },
            .{ .name = "kick-2", .kind = .kick, .params = .{ .kick = .{
                .shell = 0.33,
                .freq_end = 52,
                .freq_start_add = 81,
                .pitch_decay = 63,
                .body_decay = 14.6,
                .click_decay = 199,
                .click_freq = 3210,
                .click_mix = 1.23,
                .drive = 1.92,
                .dur_s = 0.462,
            } }, .gain = 0.414, .tune = alt_kick },
            .{
                .name = "snare",
                .kind = .snare,
                .params = .{
                    .snare = .{
                        .seed = 0x725,
                        .wire_hz = 1480,
                        .snap = 0.27,
                        .tone1_hz = 197,
                        .tone2_hz = 437,
                        .tone_decay = 14.9,
                        .tone2_decay = 6.9,
                        .noise_decay = 8.6,
                        .snappy = 0.91,
                        .drive = 1.89,
                        .dur_s = 0.81,
                        .lp_hz = 12400,
                        .hp_hz = 680,
                    },
                },
                .gain = 0.347,
            },
            .{ .name = "snare-2", .kind = .snare, .params = .{ .snare = .{
                .seed = 0x726,
                .wire_hz = 1800,
                .snap = 0.67,
                .tone1_hz = 187,
                .tone2_hz = 296,
                .tone_decay = 21,
                .noise_decay = 24,
                .snappy = 1.32,
                .drive = 1.91,
                .dur_s = 0.449,
                .lp_hz = 9710,
                .hp_hz = 1090,
            } }, .gain = 0.401, .tune = alt_snare },
            // The foot closes the pair. The plates still ring above the knock.
            .{ .name = "hihat", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.269, .decay = 18.9, .body_hz = 6160, .air_hz = 8980, .air_mix = 0.43, .metal_scale = 0.96, .plate_hz = 2490, .damping = 406, .foot_hz = 249, .attack_decay = 161, .attack_mix = 0.216 } }, .gain = 0.39 },
            .{ .name = "hat-2", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.321, .decay = 27, .body_hz = 7460, .air_hz = 10020, .air_mix = 0.95, .metal_scale = 1.04, .plate_hz = 3590, .damping = 539, .foot_hz = 189, .air_bloom_hz = 140, .attack_decay = 416, .attack_mix = 0.15 } }, .gain = 0.333, .tune = alt_hat },
            .{ .name = "open", .kind = .hat, .params = .{ .hat = .{ .dur_s = 1.61, .decay = 3.14, .body_hz = 3280, .air_hz = 7140, .air_mix = 0.39, .metal_scale = 0.81, .plate_hz = 1780, .damping = 215, .air_bloom_hz = 61, .attack_decay = 136, .attack_mix = 0.31 } }, .gain = 0.267 },
            .{ .kind = .hat, .name = "crash", .params = .{ .hat = .{ .dur_s = 2.45, .decay = 1.87, .body_hz = 3520, .air_hz = 6730, .air_mix = 0.8, .metal_scale = 0.82, .plate_hz = 1770, .damping = 186, .air_bloom_hz = 12, .attack_decay = 146, .attack_mix = 0.805 } }, .gain = 0.31, .tune = alt_crash },
            .{ .name = "clap", .kind = .clap, .params = .{ .clap = .{
                .spread_s = 0.037,
                .palm_hz = 798,
                .seed = 0x727,
                .lp_hz = 6970,
                .hp_hz = 535,
                .burst_decay = 170,
                .tail_decay = 15,
                .tail_mix = 0.63,
                .dur_s = 0.32,
            } }, .gain = 0.35 },
            // Let the rim ring against the short, woody cross-stick.
            .{ .name = "rim", .kind = .rim, .params = .{ .rim = .{
                .tone1_hz = 583,
                .tone2_hz = 1160,
                .tone_decay = 44,
                .tone2_decay_mul = 1.88,
                .click_decay = 135,
                .click_mix = 1.85,
                .rebound_s = 0.0085,
                .metal = 0.82,
                .drive = 1.92,
                .dur_s = 0.17,
            } }, .gain = 0.386 },
            .{ .name = "stick", .kind = .rim, .params = .{ .rim = .{
                .tone1_hz = 692,
                .tone2_hz = 1910,
                .tone_decay = 61,
                .tone2_decay_mul = 2.74,
                .click_decay = 260,
                .click_mix = 1.42,
                .rebound_s = 0.013,
                .drive = 1.59,
                .dur_s = 0.236,
            } }, .gain = 0.41, .tune = alt_stick },
            // Let the rack and floor toms settle close to their starting pitches.
            .{ .name = "tom-1", .kind = .tom, .params = .{ .tom = .{
                .freq_start = 174,
                .freq_end = 133,
                .pitch_decay = 34,
                .dur_s = 0.824,
                .body_decay = 6.47,
                .attack_decay = 96,
                .drive = 1.69,
                .attack_mix = 0.86,
                .upper_mix = 0.59,
                .seed = 0x721,
            } }, .gain = 0.446 },
            .{ .name = "tom-2", .kind = .tom, .params = .{ .tom = .{
                .freq_start = 102,
                .freq_end = 79,
                .pitch_decay = 26,
                .dur_s = 0.51,
                .body_decay = 9.4,
                .attack_decay = 110,
                .drive = 1.5,
                .attack_mix = 0.329,
                .upper_mix = 0.49,
                .seed = 0x722,
            } }, .gain = 0.375 },
            .{ .name = "perc-hi", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.43, .decay = 11.3, .air_hz = 8960, .air_mix = 0.32, .plate_hz = 3770, .damping = 83, .collision_hz = 810, .attack_decay = 191, .attack_mix = 0.22 } }, .gain = 0.36 },
            .{ .name = "perc-lo", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 239, .tone2_hz = 381, .body_decay = 26.4, .tone2_decay_mul = 2.03, .slap_decay = 133, .slap_mix = 1.14, .skin = 0.79, .drive = 1.89, .dur_s = 0.244, .seed = 0x724 } }, .gain = 0.403 },
            .{ .name = "ride", .kind = .hat, .params = .{ .hat = .{ .dur_s = 3.79, .decay = 0.865, .body_hz = 1510, .air_hz = 5200, .air_mix = 0.293, .metal_scale = 0.68, .plate_hz = 1520, .damping = 124, .bell_hz = 3370, .air_bloom_hz = 26, .attack_decay = 211, .attack_mix = 0.37 } }, .gain = 0.219 },
        },
    },
    .{ .name = "industrial", .category = "industrial", .tags = &.{ "wstudio", "techno" }, .room = 0.22, .pads = .{
        .{ .name = "kick", .kind = .kick, .params = .{ .kick = .{
            .grit_hz = 1360,
            .grit = 0.77,
            .freq_end = 47,
            .freq_start_add = 155,
            .pitch_decay = 51,
            .punch_hz = 505,
            .body_decay = 8,
            .click_decay = 205.0,
            .click_freq = 1170.0,
            .click_mix = 0.96,
            .drive = 6.9,
            .dur_s = 0.88,
        } }, .gain = 0.39 },
        .{ .name = "kick-2", .kind = .kick, .params = .{ .kick = .{
            .shell = 0.35,
            .grit_hz = 1970,
            .grit = 0.44,
            .freq_end = 61,
            .freq_start_add = 233,
            .pitch_decay = 79,
            .body_decay = 17,
            .click_decay = 120,
            .click_freq = 2510,
            .click_mix = 1.47,
            .drive = 4.25,
            .dur_s = 0.49,
        } }, .gain = 0.49, .tune = alt_kick },
        .{ .name = "snare", .kind = .snare, .params = .{ .snare = .{
            .seed = 0x7355,
            .wire_hz = 2020,
            .snap = 0.83,
            .tone1_hz = 141,
            .tone2_hz = 528,
            .tone_decay = 14.1,
            .noise_decay = 5.1,
            .snappy = 0.73,
            .gate_s = 0.192,
            .flam_s = 0.023,
            .drive = 3.72,
            .dur_s = 0.42,
            .lp_hz = 7630,
            .hp_hz = 1380,
        } }, .gain = 0.315 },
        .{ .name = "snare-2", .kind = .snare, .params = .{ .snare = .{
            .seed = 0x7356,
            .wire_hz = 879,
            .snap = 0.75,
            .tone1_hz = 213,
            .tone2_hz = 728,
            .tone_decay = 13.8,
            .tone2_decay = 12.4,
            .noise_decay = 19,
            .snappy = 0.94,
            .drive = 3.8,
            .dur_s = 0.57,
            .lp_hz = 6820,
        } }, .gain = 0.353, .tune = alt_snare },
        .{ .name = "hihat", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.18, .decay = 34, .body_hz = 2950, .air_hz = 6370, .air_mix = 0.18, .metal_scale = 0.6, .plate_hz = 1650, .damping = 91, .attack_decay = 153, .attack_mix = 0.38 } }, .gain = 0.33 },
        .{ .name = "hat-2", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.341, .decay = 25, .air_hz = 7130, .air_mix = 0.22, .plate_hz = 2870, .damping = 109, .collision_hz = 470, .attack_decay = 162, .attack_mix = 0.153 } }, .gain = 0.333, .tune = alt_hat },
        .{ .name = "open", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.697, .decay = 7.1, .body_hz = 3680, .air_hz = 5410, .air_mix = 0.09, .metal_scale = 0.56, .plate_hz = 1920, .damping = 97, .air_bloom_hz = 47, .attack_decay = 102, .attack_mix = 0.29 } }, .gain = 0.31 },
        .{ .name = "crash", .kind = .hat, .params = .{ .hat = .{ .dur_s = 1.61, .decay = 2.6, .body_hz = 2840, .air_hz = 5730, .air_mix = 0.29, .metal_scale = 0.49, .plate_hz = 1110, .damping = 84, .air_bloom_hz = 26, .attack_decay = 151, .attack_mix = 0.65 } }, .gain = 0.374, .tune = alt_crash },
        .{ .name = "clap", .kind = .clap, .params = .{ .clap = .{
            .spread_s = 0.06,
            .palm_hz = 2540,
            .seed = 0x737,
            .lp_hz = 5460,
            .hp_hz = 1630,
            .burst_decay = 296,
            .tail_decay = 7.6,
            .tail_mix = 0.87,
            .dur_s = 0.56,
        } }, .gain = 0.292 },
        .{ .name = "rim", .kind = .rim, .params = .{ .rim = .{
            .tone1_hz = 1089,
            .tone2_hz = 1430,
            .tone_decay = 29,
            .tone2_decay_mul = 1.24,
            .click_decay = 147,
            .click_mix = 1.5,
            .metal = 1.36,
            .drive = 2.84,
            .dur_s = 0.28,
        } }, .gain = 0.27 },
        .{ .name = "stick", .kind = .rim, .params = .{ .rim = .{
            .tone1_hz = 1740,
            .tone2_hz = 2410,
            .tone_decay = 97,
            .tone2_decay_mul = 1.68,
            .click_decay = 182,
            .click_mix = 1.16,
            .rebound_s = 0.018,
            .metal = 0.9,
            .drive = 2.43,
            .dur_s = 0.202,
        } }, .gain = 0.352, .tune = alt_stick },
        .{ .name = "tom-1", .kind = .tom, .params = .{ .tom = .{
            .freq_start = 259,
            .freq_end = 161,
            .pitch_decay = 71,
            .dur_s = 0.361,
            .body_decay = 15.9,
            .attack_decay = 86,
            .drive = 2.95,
            .attack_mix = 0.91,
            .upper_mix = 0.38,
            .fm = 3.85,
            .seed = 0x731,
        } }, .gain = 0.357 },
        .{ .name = "tom-2", .kind = .tom, .params = .{ .tom = .{
            .freq_start = 141,
            .freq_end = 67,
            .pitch_decay = 25,
            .dur_s = 0.88,
            .body_decay = 8.3,
            .attack_decay = 93,
            .drive = 2.95,
            .attack_mix = 0.56,
            .upper_mix = 0.41,
            .fm = 3.58,
            .seed = 0x732,
        } }, .gain = 0.29 },
        .{ .name = "perc-hi", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 936, .tone2_hz = 1531, .body_decay = 13.7, .tone2_decay_mul = 1.18, .slap_decay = 127, .slap_mix = 1.24, .metal = 2.12, .drive = 2.8, .dur_s = 0.47, .seed = 0x733 } }, .gain = 0.188 },
        .{ .name = "perc-lo", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 176, .tone2_hz = 326, .body_decay = 18, .tone2_decay_mul = 1.52, .slap_decay = 161, .slap_mix = 1.55, .skin = 0.54, .metal = 1.45, .drive = 3.12, .dur_s = 0.34, .seed = 0x734 } }, .gain = 0.291 },
        .{ .name = "anvil", .kind = .rim, .params = .{ .rim = .{ .tone1_hz = 682, .tone2_hz = 1094, .tone_decay = 7.6, .tone2_decay_mul = 1.05, .click_decay = 133, .click_mix = 1.57, .metal = 1.92, .drive = 2.22, .dur_s = 0.75 } }, .gain = 0.169 },
    } },
    // The second voices carry the long sub, wide snare and bright hat of the old G-funk kit.
    .{
        .name = "boombap",
        .category = "vinyl",
        .tags = &.{ "wstudio", "hip-hop", "boom-bap", "g-funk" },
        .room = 0.105,
        .lowpass_hz = 4400,
        .pads = .{
            .{ .name = "kick", .kind = .kick, .params = .{ .kick = .{
                .shell = 0.5,
                .freq_end = 59,
                .freq_start_add = 91,
                .pitch_decay = 89,
                .body_decay = 19,
                .click_decay = 99,
                .click_freq = 1360,
                .click_mix = 0.91,
                .drive = 2.43,
                .dur_s = 0.29,
            } }, .gain = 0.47 },
            .{ .name = "kick-2", .kind = .kick, .params = .{ .kick = .{
                .shell = 0.41,
                .freq_end = 50,
                .freq_start_add = 64,
                .pitch_decay = 53,
                .body_decay = 9.6,
                .click_decay = 107,
                .click_freq = 1170,
                .click_mix = 1.03,
                .drive = 2.75,
                .dur_s = 0.69,
            } }, .gain = 0.355 },
            .{ .name = "snare", .kind = .snare, .params = .{ .snare = .{
                .seed = 0x735,
                .wire_hz = 1010,
                .snap = 0.54,
                .tone1_hz = 161,
                .tone2_hz = 254,
                .tone_decay = 18.5,
                .noise_decay = 20,
                .snappy = 1.09,
                .drive = 2.51,
                .dur_s = 0.33,
                .lp_hz = 8760,
                .hp_hz = 555,
            } }, .gain = 0.384 },
            .{ .name = "snare-2", .kind = .snare, .params = .{ .snare = .{
                .seed = 0x736,
                .wire_hz = 2240,
                .snap = 0.32,
                .tone1_hz = 222,
                .tone2_hz = 412,
                .tone_decay = 33,
                .noise_decay = 25.7,
                .snappy = 1.28,
                .flam_s = 0.013,
                .drive = 1.86,
                .dur_s = 0.34,
                .lp_hz = 11800,
                .hp_hz = 1270,
            } }, .gain = 0.371 },
            .{ .name = "hihat", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.128, .decay = 41, .body_hz = 4410, .air_hz = 7500, .air_mix = 0.64, .metal_scale = 0.75, .plate_hz = 2180, .damping = 433, .attack_decay = 194, .attack_mix = 0.16 } }, .gain = 0.385 },
            .{ .name = "hat-2", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.163, .decay = 49, .body_hz = 10360, .air_hz = 9780, .air_mix = 1.17, .metal_scale = 1.44, .air_bloom_hz = 156, .attack_decay = 253, .attack_mix = 0.134 } }, .gain = 0.306 },
            .{ .name = "open", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.317, .decay = 15.8, .body_hz = 6090, .air_hz = 11270, .air_mix = 0.76, .metal_scale = 1.12, .plate_hz = 3640, .damping = 177, .air_bloom_hz = 115, .attack_mix = 0.27 } }, .gain = 0.352 },
            .{ .name = "crash", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.84, .decay = 4.8, .body_hz = 3620, .air_hz = 9460, .air_mix = 0.72, .metal_scale = 0.79, .plate_hz = 2440, .damping = 266, .air_bloom_hz = 37, .attack_decay = 245, .attack_mix = 0.672 } }, .gain = 0.348, .tune = alt_crash },
            .{ .name = "clap", .kind = .clap, .params = .{ .clap = .{
                .spread_s = 0.041,
                .palm_hz = 1340,
                .seed = 0x747,
                .lp_hz = 5750,
                .hp_hz = 670,
                .burst_decay = 155,
                .tail_decay = 11.4,
                .tail_mix = 0.97,
                .dur_s = 0.36,
            } }, .gain = 0.353 },
            .{ .name = "rim", .kind = .rim, .params = .{ .rim = .{
                .tone1_hz = 492,
                .tone2_hz = 997,
                .tone_decay = 72,
                .tone2_decay_mul = 2.1,
                .click_decay = 162,
                .click_mix = 1.6,
                .rebound_s = 0.006,
                .metal = 0.45,
                .drive = 2.8,
                .dur_s = 0.113,
            } }, .gain = 0.382 },
            .{ .name = "stick", .kind = .rim, .params = .{ .rim = .{
                .tone1_hz = 1017,
                .tone2_hz = 2807,
                .tone_decay = 103,
                .tone2_decay_mul = 2.62,
                .click_decay = 149,
                .click_mix = 1.27,
                .drive = 1.93,
                .dur_s = 0.165,
            } }, .gain = 0.433, .tune = alt_stick },
            .{ .name = "tom-1", .kind = .tom, .params = .{ .tom = .{
                .freq_start = 172,
                .freq_end = 137,
                .pitch_decay = 53,
                .dur_s = 0.331,
                .body_decay = 16.3,
                .attack_decay = 118,
                .drive = 1.72,
                .attack_mix = 0.52,
                .upper_mix = 0.59,
                .seed = 0x741,
            } }, .gain = 0.411 },
            .{ .name = "tom-2", .kind = .tom, .params = .{ .tom = .{
                .freq_start = 118,
                .freq_end = 85,
                .pitch_decay = 61,
                .dur_s = 0.424,
                .body_decay = 14.9,
                .attack_decay = 75,
                .drive = 1.97,
                .attack_mix = 0.55,
                .upper_mix = 0.43,
                .seed = 0x742,
            } }, .gain = 0.381 },
            .{ .name = "perc-hi", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.21, .decay = 29.2, .air_hz = 10700, .air_mix = 1.36, .plate_hz = 3240, .damping = 316, .collision_hz = 943, .air_bloom_hz = 33 } }, .gain = 0.333 },
            .{ .name = "perc-lo", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 298, .tone2_hz = 612, .body_decay = 34.3, .tone2_decay_mul = 2.95, .slap_decay = 124, .slap_mix = 1.38, .skin = 0.72, .drive = 2.23, .dur_s = 0.165, .seed = 0x744 } }, .gain = 0.325 },
            .{ .name = "zap", .kind = .tom, .params = .{ .tom = .{ .freq_start = 1460, .freq_end = 164, .pitch_decay = 22, .dur_s = 0.33, .body_decay = 16.5, .attack_decay = 196, .drive = 1.94, .attack_mix = 0.11, .fm = 0.35, .seed = 0x745 } }, .gain = 0.23 },
        },
    },
    // The F1 sub plays the bassline. Stack the short kick on top for definition.
    .{
        .name = "trap",
        .category = "sub",
        .tags = &.{ "wstudio", "trap", "hip-hop" },
        .pads = .{
            .{ .name = "kick", .kind = .kick, .params = .{ .kick = .{
                .grit_hz = 278,
                .grit = 0.105,
                .freq_end = 43.65,
                .freq_start_add = 106,
                .pitch_decay = 95,
                .punch_hz = 224,
                .hold_s = 0.309,
                .body_decay = 2.1,
                .click_decay = 291,
                .click_freq = 1860,
                .click_mix = 0.49,
                .drive = 4.27,
                .dur_s = 2.7,
            } }, .gain = 0.268 },
            .{ .name = "kick-2", .kind = .kick, .params = .{ .kick = .{
                .freq_end = 45.4,
                .freq_start_add = 179,
                .pitch_decay = 79,
                .punch_hz = 661,
                .body_decay = 24,
                .click_decay = 319,
                .click_freq = 2170,
                .click_mix = 0.78,
                .drive = 4.62,
                .dur_s = 0.342,
            } }, .gain = 0.42 },
            .{ .name = "snare", .kind = .snare, .params = .{ .snare = .{
                .seed = 0x755,
                .snap = 0.48,
                .tone1_hz = 176,
                .tone2_hz = 337,
                .tone_decay = 39,
                .noise_decay = 34,
                .snappy = 0.73,
                .flam_s = 0.011,
                .drive = 1.76,
                .dur_s = 0.24,
                .lp_hz = 5280,
                .hp_hz = 640,
            } }, .gain = 0.403 },
            .{ .name = "snare-2", .kind = .snare, .params = .{ .snare = .{
                .seed = 0x756,
                .wire_hz = 1720,
                .snap = 0.5,
                .tone1_hz = 427,
                .tone2_hz = 869,
                .tone_decay = 57,
                .noise_decay = 56,
                .snappy = 0.92,
                .drive = 2.93,
                .dur_s = 0.17,
                .lp_hz = 9240,
                .hp_hz = 1570,
            } }, .gain = 0.372 },
            // A tight tick for rolls and a looser hiss for accents.
            .{ .name = "hihat", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.079, .decay = 65, .body_hz = 6370, .air_hz = 10830, .air_mix = 0.29, .metal_scale = 1.31, .plate_hz = 3710, .damping = 172, .attack_decay = 250, .attack_mix = 0.088 } }, .gain = 0.449 },
            .{ .name = "hat-2", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.318, .decay = 27, .body_hz = 5390, .air_hz = 7350, .air_mix = 0.62, .metal_scale = 1.01, .plate_hz = 3360, .damping = 330, .air_bloom_hz = 134, .attack_decay = 369, .attack_mix = 0.133 } }, .gain = 0.286 },
            .{ .name = "open", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.323, .decay = 15.9, .body_hz = 6480, .air_hz = 9940, .air_mix = 0.28, .metal_scale = 1.19, .plate_hz = 3890, .damping = 188, .air_bloom_hz = 113, .attack_mix = 0.2 } }, .gain = 0.37 },
            .{ .name = "crash", .kind = .hat, .params = .{ .hat = .{ .dur_s = 1.22, .decay = 3.55, .body_hz = 6950, .air_hz = 11910, .air_mix = 0.69, .metal_scale = 1.24, .plate_hz = 3660, .damping = 211, .air_bloom_hz = 28, .attack_decay = 206, .attack_mix = 0.596 } }, .gain = 0.364, .tune = alt_crash },
            .{ .name = "clap", .kind = .clap, .params = .{ .clap = .{
                .spread_s = 0.019,
                .palm_hz = 1270,
                .seed = 0x757,
                .lp_hz = 4270,
                .hp_hz = 1020,
                .burst_decay = 310,
                .tail_decay = 16,
                .tail_mix = 1.11,
                .dur_s = 0.31,
            } }, .gain = 0.346 },
            .{ .name = "rim", .kind = .rim, .params = .{ .rim = .{
                .tone1_hz = 1220,
                .tone2_hz = 2190,
                .tone_decay = 48,
                .tone2_decay_mul = 1.47,
                .click_decay = 259,
                .click_mix = 0.48,
                .metal = 0.23,
                .drive = 1.75,
                .dur_s = 0.142,
            } }, .gain = 0.331 },
            .{ .name = "stick", .kind = .rim, .params = .{ .rim = .{
                .tone1_hz = 1860,
                .tone2_hz = 3420,
                .tone_decay = 166,
                .tone2_decay_mul = 1.38,
                .click_decay = 292,
                .click_mix = 1.26,
                .rebound_s = 0.011,
                .drive = 2.02,
                .dur_s = 0.125,
            } }, .gain = 0.369, .tune = alt_stick },
            .{ .name = "tom-1", .kind = .tom, .params = .{ .tom = .{
                .freq_start = 399,
                .freq_end = 203,
                .pitch_decay = 69,
                .dur_s = 0.233,
                .body_decay = 20.6,
                .attack_decay = 303,
                .drive = 1.9,
                .attack_mix = 0.49,
                .fm = 0.31,
                .seed = 0x7d1,
            } }, .gain = 0.38 },
            .{ .name = "tom-2", .kind = .tom, .params = .{ .tom = .{
                .freq_start = 240,
                .freq_end = 109,
                .pitch_decay = 56,
                .dur_s = 0.395,
                .body_decay = 18.4,
                .attack_decay = 192,
                .drive = 2.36,
                .attack_mix = 0.34,
                .fm = 0.07,
                .seed = 0x7d2,
            } }, .gain = 0.336 },
            .{ .name = "perc-hi", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.317, .decay = 14.6, .air_hz = 11370, .air_mix = 0.95, .plate_hz = 4510, .damping = 104, .bell_hz = 2480, .collision_hz = 1290, .air_bloom_hz = 63, .attack_mix = 0.09 } }, .gain = 0.269 },
            .{ .name = "perc-lo", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 256, .tone2_hz = 572, .body_decay = 23.8, .tone2_decay_mul = 1.98, .slap_decay = 140, .slap_mix = 1.25, .skin = 0.35, .metal = 0.38, .drive = 2.86, .dur_s = 0.277, .seed = 0x7d4 } }, .gain = 0.249 },
            // Let the dive settle on D1 under the 808.
            .{ .name = "dive", .kind = .tom, .params = .{ .tom = .{ .freq_start = 231, .freq_end = 36.71, .pitch_decay = 6.1, .dur_s = 1.26, .body_decay = 3.72, .attack_decay = 209, .drive = 1.8, .attack_mix = 0.078, .fm = 0.11, .seed = 0x7d5 } }, .gain = 0.197 },
        },
    },
    // The snare carries the break. Leave room for ghosts between backbeats at 170 BPM.
    .{
        .name = "breaks",
        .category = "breakbeat",
        .tags = &.{ "wstudio", "jungle", "drum-and-bass" },
        .room = 0.135,
        .lowpass_hz = 8500,
        .pads = .{
            .{ .name = "kick", .kind = .kick, .params = .{ .kick = .{
                .shell = 0.55,
                .freq_end = 66,
                .freq_start_add = 165,
                .pitch_decay = 98,
                .body_decay = 24,
                .click_decay = 183,
                .click_freq = 2880,
                .click_mix = 1.08,
                .drive = 2.51,
                .dur_s = 0.25,
            } }, .gain = 0.489 },
            .{ .name = "kick-2", .kind = .kick, .params = .{ .kick = .{
                .shell = 0.32,
                .freq_end = 49,
                .freq_start_add = 102,
                .pitch_decay = 76,
                .punch_hz = 191,
                .body_decay = 13.7,
                .click_decay = 158,
                .click_freq = 2610,
                .click_mix = 0.63,
                .drive = 2.78,
                .dur_s = 0.48,
            } }, .gain = 0.364 },
            .{ .name = "snare", .kind = .snare, .params = .{ .snare = .{
                .seed = 0x765,
                .wire_hz = 2760,
                .snap = 0.63,
                .tone1_hz = 231,
                .tone2_hz = 367,
                .tone_decay = 32,
                .noise_decay = 23.8,
                .snappy = 1.54,
                .drive = 2.99,
                .dur_s = 0.38,
                .lp_hz = 16300,
                .hp_hz = 990,
            } }, .gain = 0.343 },
            // Choked ghost with a softer attack for rolls.
            .{ .name = "snare-2", .kind = .snare, .params = .{ .snare = .{
                .seed = 0x766,
                .wire_hz = 1540,
                .snap = 0.19,
                .tone1_hz = 197,
                .tone2_hz = 313,
                .tone_decay = 59,
                .noise_decay = 46,
                .snappy = 1.76,
                .drive = 1.62,
                .dur_s = 0.155,
                .lp_hz = 10450,
                .hp_hz = 1060,
            } }, .gain = 0.373 },
            .{ .name = "hihat", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.093, .decay = 56, .body_hz = 5750, .air_hz = 8420, .air_mix = 0.14, .metal_scale = 0.76, .plate_hz = 2090, .damping = 154, .attack_decay = 329, .attack_mix = 0.119 } }, .gain = 0.463 },
            .{ .name = "hat-2", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.409, .decay = 19.5, .body_hz = 5730, .air_hz = 8780, .air_mix = 0.41, .metal_scale = 0.7, .plate_hz = 2560, .damping = 368, .foot_hz = 233, .air_bloom_hz = 107, .attack_decay = 278, .attack_mix = 0.23 } }, .gain = 0.296 },
            .{ .name = "open", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.412, .decay = 10.4, .body_hz = 4000, .air_hz = 8570, .air_mix = 0.37, .metal_scale = 0.96, .plate_hz = 2260, .damping = 305, .air_bloom_hz = 85, .attack_decay = 316, .attack_mix = 0.31 } }, .gain = 0.352 },
            .{ .name = "crash", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.787, .decay = 5.81, .body_hz = 5420, .air_hz = 9770, .air_mix = 0.668, .metal_scale = 1.15, .plate_hz = 3170, .damping = 209, .air_bloom_hz = 47, .attack_decay = 287, .attack_mix = 0.548 } }, .gain = 0.373, .tune = alt_crash },
            .{ .name = "clap", .kind = .clap, .params = .{ .clap = .{
                .spread_s = 0.018,
                .palm_hz = 1870,
                .seed = 0x767,
                .lp_hz = 6710,
                .hp_hz = 1100,
                .burst_decay = 217,
                .tail_decay = 22,
                .tail_mix = 0.69,
                .dur_s = 0.19,
            } }, .gain = 0.359 },
            .{ .name = "rim", .kind = .rim, .params = .{ .rim = .{
                .tone1_hz = 990,
                .tone2_hz = 1760,
                .tone_decay = 91,
                .tone2_decay_mul = 1.43,
                .click_decay = 249,
                .click_mix = 1.7,
                .rebound_s = 0.009,
                .metal = 0.93,
                .drive = 2.39,
                .dur_s = 0.097,
            } }, .gain = 0.385 },
            .{ .name = "stick", .kind = .rim, .params = .{ .rim = .{
                .tone1_hz = 1390,
                .tone2_hz = 3836,
                .tone_decay = 149,
                .tone2_decay_mul = 2.44,
                .click_decay = 158,
                .click_mix = 1.71,
                .drive = 1.94,
                .dur_s = 0.118,
            } }, .gain = 0.394, .tune = alt_stick },
            .{ .name = "tom-1", .kind = .tom, .params = .{ .tom = .{
                .freq_start = 246,
                .freq_end = 196,
                .pitch_decay = 64,
                .dur_s = 0.269,
                .body_decay = 19.5,
                .attack_decay = 140,
                .drive = 2.34,
                .attack_mix = 0.81,
                .upper_mix = 0.73,
                .seed = 0x7e1,
            } }, .gain = 0.411 },
            .{ .name = "tom-2", .kind = .tom, .params = .{ .tom = .{
                .freq_start = 167,
                .freq_end = 119,
                .pitch_decay = 46,
                .dur_s = 0.33,
                .body_decay = 15.4,
                .attack_decay = 173,
                .drive = 2.05,
                .attack_mix = 0.61,
                .upper_mix = 0.63,
                .seed = 0x7e2,
            } }, .gain = 0.403 },
            .{ .name = "perc-hi", .kind = .hat, .params = .{ .hat = .{ .air_bloom_hz = 199, .dur_s = 0.18, .decay = 27, .air_hz = 8810, .air_mix = 0.35, .plate_hz = 2960, .damping = 109, .collision_hz = 445, .attack_mix = 0.17 } }, .gain = 0.38 },
            .{ .name = "perc-lo", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 387, .tone2_hz = 622, .body_decay = 49, .tone2_decay_mul = 2.78, .slap_decay = 209, .slap_mix = 1.33, .skin = 0.74, .metal = 0.36, .drive = 2.57, .dur_s = 0.137, .seed = 0x7e4 } }, .gain = 0.371 },
            .{ .name = "ride", .kind = .hat, .params = .{ .hat = .{ .dur_s = 1.08, .decay = 3.82, .body_hz = 6720, .air_hz = 10020, .air_mix = 0.35, .metal_scale = 1.28, .plate_hz = 2630, .damping = 163, .bell_hz = 3290, .attack_decay = 235, .attack_mix = 0.59 } }, .gain = 0.32 },
        },
    },
    // Round live shells and a gated room, with bright technopop accents.
    .{ .name = "citypop", .category = "digital", .tags = &.{ "wstudio", "city-pop", "funk", "technopop", "kawaii" }, .room = 0.19, .lowpass_hz = 12500, .pads = .{
        .{ .name = "kick", .kind = .kick, .params = .{ .kick = .{
            .shell = 0.14,
            .freq_end = 57,
            .freq_start_add = 152,
            .pitch_decay = 72,
            .punch_hz = 343,
            .body_decay = 17.2,
            .click_decay = 209,
            .click_freq = 2650,
            .click_mix = 0.96,
            .drive = 2.38,
            .dur_s = 0.37,
        } }, .gain = 0.378 },
        .{ .name = "kick-2", .kind = .kick, .params = .{ .kick = .{
            .shell = 0.16,
            .freq_end = 64,
            .freq_start_add = 98,
            .pitch_decay = 101,
            .punch_hz = 285,
            .body_decay = 32,
            .click_decay = 171,
            .click_freq = 1790,
            .click_mix = 1.29,
            .drive = 1.72,
            .dur_s = 0.202,
        } }, .gain = 0.421 },
        .{ .name = "snare", .kind = .snare, .params = .{ .snare = .{
            .seed = 0x7d6,
            .wire_hz = 1260,
            .snap = 0.41,
            .tone1_hz = 192,
            .tone2_hz = 316,
            .tone_decay = 18.5,
            .noise_decay = 6.2,
            .snappy = 1.06,
            .gate_s = 0.126,
            .drive = 1.83,
            .dur_s = 0.33,
            .lp_hz = 9470,
            .hp_hz = 950,
        } }, .gain = 0.347 },
        .{ .name = "snare-2", .kind = .snare, .params = .{ .snare = .{
            .seed = 0x7d7,
            .snap = 0.58,
            .tone1_hz = 349,
            .tone2_hz = 518,
            .tone_decay = 40,
            .noise_decay = 53,
            .snappy = 0.69,
            .drive = 1.94,
            .dur_s = 0.176,
            .lp_hz = 9150,
            .hp_hz = 1030,
        } }, .gain = 0.39 },
        .{ .name = "hihat", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.101, .decay = 47, .body_hz = 6350, .air_hz = 9110, .air_mix = 0.49, .metal_scale = 1.32, .plate_hz = 4550, .damping = 275, .foot_hz = 259, .air_bloom_hz = 146, .attack_decay = 186, .attack_mix = 0.28 } }, .gain = 0.342 },
        .{ .name = "hat-2", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.08, .decay = 84, .body_hz = 6330, .air_hz = 7410, .air_mix = 0.27, .metal_scale = 0.94, .plate_hz = 3130, .damping = 105, .bell_hz = 4270, .attack_decay = 240, .attack_mix = 0.177 } }, .gain = 0.343 },
        .{ .name = "open", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.257, .decay = 20.6, .body_hz = 5220, .air_hz = 8720, .air_mix = 0.41, .metal_scale = 0.94, .plate_hz = 3330, .damping = 109, .air_bloom_hz = 160, .attack_decay = 281, .attack_mix = 0.34 } }, .gain = 0.366 },
        .{ .name = "crash", .kind = .hat, .params = .{ .hat = .{ .dur_s = 1.21, .decay = 4.11, .body_hz = 8070, .air_hz = 10730, .air_mix = 0.75, .metal_scale = 1.39, .plate_hz = 2760, .damping = 195, .air_bloom_hz = 51, .attack_decay = 158, .attack_mix = 0.747 } }, .gain = 0.376, .tune = alt_crash },
        .{ .name = "clap", .kind = .clap, .params = .{ .clap = .{
            .spread_s = 0.029,
            .palm_hz = 1800,
            .seed = 0x7d8,
            .lp_hz = 7760,
            .hp_hz = 1250,
            .burst_decay = 285,
            .tail_decay = 11.5,
            .tail_mix = 0.88,
            .dur_s = 0.44,
        } }, .gain = 0.355 },
        .{ .name = "rim", .kind = .rim, .params = .{ .rim = .{
            .tone1_hz = 888,
            .tone2_hz = 2370,
            .tone_decay = 36,
            .tone2_decay_mul = 2.12,
            .click_decay = 189,
            .click_mix = 0.63,
            .rebound_s = 0.018,
            .metal = 0.46,
            .drive = 1.64,
            .dur_s = 0.196,
        } }, .gain = 0.318 },
        .{ .name = "stick", .kind = .rim, .params = .{ .rim = .{
            .tone1_hz = 1700,
            .tone2_hz = 2910,
            .tone_decay = 74,
            .tone2_decay_mul = 2.27,
            .click_decay = 190,
            .click_mix = 0.65,
            .metal = 0.12,
            .drive = 1.69,
            .dur_s = 0.209,
        } }, .gain = 0.365, .tune = alt_stick },
        .{ .name = "tom-1", .kind = .tom, .params = .{ .tom = .{
            .freq_start = 329,
            .freq_end = 163,
            .pitch_decay = 15.8,
            .dur_s = 0.47,
            .body_decay = 11.2,
            .attack_decay = 224,
            .drive = 1.78,
            .attack_mix = 0.49,
            .fm = 0.63,
            .seed = 0x761,
        } }, .gain = 0.293 },
        .{ .name = "tom-2", .kind = .tom, .params = .{ .tom = .{
            .freq_start = 221,
            .freq_end = 94,
            .pitch_decay = 13.7,
            .dur_s = 0.64,
            .body_decay = 8.5,
            .attack_decay = 181,
            .drive = 1.59,
            .attack_mix = 0.36,
            .fm = 0.29,
            .seed = 0x762,
        } }, .gain = 0.309 },
        .{ .name = "perc-hi", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 690, .tone2_hz = 1007, .body_decay = 12, .tone2_decay_mul = 1.4, .slap_decay = 309, .slap_mix = 0.77, .metal = 1.03, .drive = 1.66, .dur_s = 0.444, .seed = 0x763 } }, .gain = 0.278 },
        .{ .name = "perc-lo", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 162, .tone2_hz = 258, .body_decay = 13.1, .tone2_decay_mul = 2.66, .slap_decay = 311, .slap_mix = 0.48, .skin = 0.27, .drive = 1.56, .dur_s = 0.438, .seed = 0x764 } }, .gain = 0.352 },
        .{ .name = "gated", .kind = .snare, .params = .{ .snare = .{ .seed = 0x7d8, .snap = 0.48, .wire_hz = 1150, .flam_s = 0.022, .snappy = 1.19, .tone1_hz = 153, .tone2_hz = 244, .tone_decay = 17, .noise_decay = 1.9, .gate_s = 0.21, .drive = 2.36, .dur_s = 0.5, .lp_hz = 6200, .hp_hz = 490 } }, .gain = 0.31 },
    } },
    // Tracker drums use the 4-bit triangle, pulse and noise channels.
    // The short noise register gives the second snare its pitched buzz.
    .{
        .name = "chiptune",
        .category = "8-bit",
        .tags = &.{ "wstudio", "chiptune", "game" },
        .pads = .{
            // Two octaves of triangle bend behind a frame of noise.
            .{ .name = "kick", .kind = .chip, .params = .{ .chip = .{
                .source = .triangle,
                .freq_start = 220,
                .freq_end = 55,
                .pitch_decay = 87,
                .decay = 9.4,
                .noise_mix = 0.14,
                .noise_index = 5,
                .dur_s = 0.362,
                .seed = 0x21,
            } }, .gain = 0.423 },
            // The other way to write it: a 50% pulse instead of the triangle,
            // which is louder and harder because a pulse is a square edge.
            .{ .name = "kick-2", .kind = .chip, .params = .{ .chip = .{
                .source = .pulse,
                .duty = 0.5,
                .freq_start = 296,
                .freq_end = 66,
                .pitch_decay = 149,
                .decay = 24,
                .noise_mix = 0.14,
                .noise_index = 7,
                .noise_decay = 151,
                .dur_s = 0.163,
                .seed = 0x22,
            } }, .gain = 0.356 },
            // Step down through noise periods in place of a filter envelope.
            .{ .name = "snare", .kind = .chip, .params = .{ .chip = .{
                .decay = 19,
                .noise_index = 4,
                .noise_index_end = 12,
                .dur_s = 0.17,
                .seed = 0x23,
            } }, .gain = 0.187 },
            // Some 93-step sequences sit high for 77 steps. Choose balanced
            // ones for the snare and hat so their buzz carries little DC.
            .{ .name = "snare-2", .kind = .chip, .params = .{ .chip = .{
                .short = true,
                .decay = 34,
                .noise_index = 4,
                .noise_index_end = 7,
                .dur_s = 0.1,
                .seed = 0x35,
            } }, .gain = 0.198 },
            // A chip noise burst spends most of its attack near full scale.
            .{ .name = "hihat", .kind = .chip, .params = .{ .chip = .{
                .noise_index = 1,
                .decay = 162,
                .dur_s = 0.035,
                .seed = 0x25,
            } }, .gain = 0.113 },
            .{ .name = "hat-2", .kind = .chip, .params = .{ .chip = .{
                .noise_index_end = 6,
                .short = true,
                .noise_index = 4,
                .decay = 85,
                .dur_s = 0.066,
                .seed = 0x1d,
            } }, .gain = 0.097 },
            .{ .name = "open", .kind = .chip, .params = .{ .chip = .{
                .noise_index_end = 6,
                .noise_index = 2,
                .decay = 13.8,
                .dur_s = 0.253,
                .seed = 0x27,
            } }, .gain = 0.109 },
            .{ .name = "crash", .kind = .chip, .params = .{ .chip = .{
                .noise_index_end = 10,
                .noise_index = 4,
                .decay = 5.6,
                .dur_s = 0.65,
                .seed = 0x28,
            } }, .gain = 0.079 },
            // A chip clap is the same noise hit written on three rows in a
            // row, so it is one envelope retriggered twice, not a new voice.
            .{ .name = "clap", .kind = .chip, .params = .{ .chip = .{
                .noise_index_end = 8,
                .noise_index = 5,
                .decay = 103,
                .bursts = 3,
                .burst_gap_s = 0.0125,
                .dur_s = 0.113,
                .seed = 0x29,
            } }, .gain = 0.159 },
            // A pitched pulse for the rim, a narrow tick for the stick.
            .{ .name = "rim", .kind = .chip, .params = .{ .chip = .{
                .pitch_decay = 217,
                .source = .pulse,
                .duty = 0.25,
                .freq_start = 1340,
                .freq_end = 921,
                .decay = 125,
                .dur_s = 0.053,
                .seed = 0x2a,
            } }, .gain = 0.314 },
            .{ .name = "stick", .kind = .chip, .params = .{ .chip = .{
                .source = .pulse,
                .duty = 0.125,
                .freq_start = 3330,
                .freq_end = 3330,
                .decay = 216,
                .dur_s = 0.034,
                .seed = 0x2b,
            } }, .gain = 0.385 },
            .{ .name = "tom-1", .kind = .chip, .params = .{ .chip = .{
                .source = .triangle,
                .freq_start = 463,
                .freq_end = 199,
                .pitch_decay = 55,
                .decay = 22,
                .noise_mix = 0.1,
                .noise_index = 5,
                .dur_s = 0.161,
                .seed = 0x2c,
            } }, .gain = 0.42 },
            .{ .name = "tom-2", .kind = .chip, .params = .{ .chip = .{
                .source = .triangle,
                .freq_start = 242,
                .freq_end = 94,
                .pitch_decay = 27,
                .decay = 16,
                .noise_mix = 0.09,
                .noise_index = 9,
                .dur_s = 0.223,
                .seed = 0x2d,
            } }, .gain = 0.416 },
            .{ .name = "perc-hi", .kind = .chip, .params = .{ .chip = .{
                .source = .pulse,
                .duty = 0.5,
                .freq_start = 1910,
                .freq_end = 1320,
                .pitch_decay = 223,
                .decay = 68,
                .dur_s = 0.081,
                .seed = 0x2e,
            } }, .gain = 0.237 },
            .{ .name = "perc-lo", .kind = .chip, .params = .{ .chip = .{
                .noise_mix = 0.13,
                .noise_index = 8,
                .noise_decay = 139,
                .source = .pulse,
                .duty = 0.25,
                .freq_start = 675,
                .freq_end = 339,
                .pitch_decay = 90,
                .decay = 41,
                .dur_s = 0.127,
                .seed = 0x2f,
            } }, .gain = 0.372 },
            // Retrigger the volume partway through the falling pitch macro.
            .{ .name = "blip", .kind = .chip, .params = .{ .chip = .{
                .bursts = 2,
                .burst_gap_s = 0.046,
                .source = .pulse,
                .duty = 0.25,
                .freq_start = 1580,
                .freq_end = 187,
                .pitch_decay = 52,
                .decay = 29,
                .dur_s = 0.179,
                .seed = 0x30,
            } }, .gain = 0.251 },
        },
    },
    .{
        .name = "vaporwave",
        .category = "tape",
        .tags = &.{ "wstudio", "vaporwave", "chill" },
        .room = 0.22,
        .lowpass_hz = 2800,
        .pads = .{
            .{ .name = "kick", .kind = .kick, .params = .{ .kick = .{
                .shell = 0.18,
                .freq_end = 47,
                .freq_start_add = 67,
                .pitch_decay = 25,
                .body_decay = 6.4,
                .click_decay = 500.0,
                .click_freq = 900.0,
                .click_mix = 0.08,
                .drive = 1.85,
                .dur_s = 0.73,
            } }, .gain = 0.356 },
            .{ .name = "kick-2", .kind = .kick, .params = .{ .kick = .{
                .shell = 0.52,
                .freq_end = 54,
                .freq_start_add = 87,
                .pitch_decay = 63,
                .body_decay = 18.3,
                .click_decay = 159,
                .click_freq = 1470,
                .click_mix = 0.87,
                .drive = 2.29,
                .dur_s = 0.41,
            } }, .gain = 0.388, .tune = alt_kick },
            .{ .name = "snare", .kind = .snare, .params = .{ .snare = .{
                .snap = 0.17,
                .tone1_hz = 142,
                .tone2_hz = 214,
                .tone_decay = 13,
                .noise_decay = 4.6,
                .snappy = 1.31,
                .gate_s = 0.286,
                .flam_s = 0.034,
                .drive = 1.61,
                .dur_s = 0.57,
                .lp_hz = 6610,
                .hp_hz = 480,
            } }, .gain = 0.39 },
            .{ .name = "snare-2", .kind = .snare, .params = .{ .snare = .{
                .seed = 0x7b6,
                .wire_hz = 1290,
                .snap = 0.29,
                .tone1_hz = 223,
                .tone2_hz = 332,
                .tone_decay = 24,
                .noise_decay = 20,
                .snappy = 0.83,
                .drive = 1.96,
                .dur_s = 0.4,
                .lp_hz = 5330,
                .hp_hz = 950,
            } }, .gain = 0.367, .tune = alt_snare },
            .{ .name = "hihat", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.227, .decay = 26, .body_hz = 3120, .air_hz = 5490, .air_mix = 0.4, .metal_scale = 0.53, .plate_hz = 1620, .damping = 230, .attack_decay = 199, .attack_mix = 0.23 } }, .gain = 0.34 },
            .{ .name = "hat-2", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.129, .decay = 79, .body_hz = 6280, .air_hz = 5250, .air_mix = 0.26, .metal_scale = 0.81, .plate_hz = 2170, .damping = 171, .attack_mix = 0.17 } }, .gain = 0.424, .tune = alt_hat },
            .{ .name = "open", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.65, .decay = 7, .body_hz = 3010, .air_hz = 6920, .air_mix = 0.51, .metal_scale = 0.59, .plate_hz = 1960, .damping = 197, .air_bloom_hz = 52, .attack_decay = 125, .attack_mix = 0.26 } }, .gain = 0.31 },
            .{ .name = "crash", .kind = .hat, .params = .{ .hat = .{ .dur_s = 1.48, .decay = 2.85, .body_hz = 3210, .air_hz = 5820, .air_mix = 0.61, .metal_scale = 0.6, .plate_hz = 1390, .damping = 198, .air_bloom_hz = 11, .attack_decay = 139, .attack_mix = 0.7 } }, .gain = 0.33, .tune = alt_crash },
            .{ .name = "clap", .kind = .clap, .params = .{ .clap = .{
                .spread_s = 0.054,
                .palm_hz = 971,
                .seed = 0x797,
                .lp_hz = 3430,
                .hp_hz = 575,
                .burst_decay = 149,
                .tail_decay = 7.6,
                .tail_mix = 1.24,
                .dur_s = 0.62,
            } }, .gain = 0.332 },
            .{ .name = "rim", .kind = .rim, .params = .{ .rim = .{
                .tone1_hz = 559,
                .tone2_hz = 1280,
                .tone_decay = 25,
                .tone2_decay_mul = 1.33,
                .click_decay = 128,
                .click_mix = 0.8,
                .metal = 0.49,
                .drive = 1.55,
                .dur_s = 0.215,
            } }, .gain = 0.311 },
            .{ .name = "stick", .kind = .rim, .params = .{ .rim = .{
                .tone1_hz = 933,
                .tone2_hz = 2575,
                .tone_decay = 64,
                .tone2_decay_mul = 2.31,
                .click_decay = 127,
                .click_mix = 1.2,
                .rebound_s = 0.022,
                .drive = 1.45,
                .dur_s = 0.261,
            } }, .gain = 0.378, .tune = alt_stick },
            .{ .name = "tom-1", .kind = .tom, .params = .{ .tom = .{
                .freq_start = 166,
                .freq_end = 111,
                .pitch_decay = 19,
                .dur_s = 0.771,
                .body_decay = 7.8,
                .attack_decay = 107,
                .drive = 1.61,
                .attack_mix = 0.29,
                .upper_mix = 0.289,
                .fm = 0.16,
                .seed = 0x791,
            } }, .gain = 0.341 },
            .{ .name = "tom-2", .kind = .tom, .params = .{ .tom = .{
                .freq_start = 123,
                .freq_end = 71,
                .pitch_decay = 11,
                .dur_s = 1.123,
                .body_decay = 6.3,
                .attack_decay = 106,
                .drive = 1.27,
                .attack_mix = 0.36,
                .upper_mix = 0.48,
                .fm = 0.12,
                .seed = 0x792,
            } }, .gain = 0.305 },
            .{ .name = "perc-hi", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 440, .tone2_hz = 1540, .body_decay = 6.9, .tone2_decay_mul = 2.31, .slap_decay = 185, .slap_mix = 0.31, .metal = 0.287, .drive = 1.18, .dur_s = 0.812, .seed = 0x793 } }, .gain = 0.233 },
            .{ .name = "perc-lo", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 220, .tone2_hz = 873, .body_decay = 16, .tone2_decay_mul = 1.79, .slap_decay = 199, .slap_mix = 0.62, .skin = 0.15, .drive = 1.27, .dur_s = 0.391, .seed = 0x794 } }, .gain = 0.323 },
            .{ .name = "wash", .kind = .hat, .params = .{ .hat = .{ .dur_s = 2.87, .decay = 1.98, .body_hz = 2330, .air_hz = 3870, .air_mix = 0.92, .metal_scale = 0.38, .plate_hz = 1230, .damping = 169, .air_bloom_hz = 2.2 } }, .gain = 0.156 },
        },
    },
    .{ .name = "hardcore", .category = "distorted", .lowpass_hz = 9800, .tags = &.{ "wstudio", "j-core", "hardcore" }, .pads = .{
        .{ .name = "kick", .kind = .kick, .params = .{ .kick = .{
            .grit_hz = 750,
            .grit = 1.16,
            .freq_end = 46.25,
            .freq_start_add = 196,
            .pitch_decay = 36,
            .hold_s = 0.177,
            .tok_s = 0.071,
            .body_decay = 15.8,
            .click_decay = 205,
            .click_freq = 1570,
            .click_mix = 1.69,
            .drive = 15.7,
            .dur_s = 0.559,
        } }, .gain = 0.357 },
        .{ .name = "kick-2", .kind = .kick, .params = .{ .kick = .{
            .grit_hz = 1450,
            .grit = 1.79,
            .freq_end = 55,
            .freq_start_add = 700,
            .pitch_decay = 80,
            .punch_hz = 1830,
            .hold_s = 0.07,
            .body_decay = 19,
            .click_decay = 189,
            .click_freq = 3510,
            .click_mix = 1.62,
            .drive = 13.8,
            .dur_s = 0.683,
        } }, .gain = 0.411, .tune = alt_kick },
        .{ .name = "snare", .kind = .snare, .params = .{ .snare = .{
            .seed = 0x7c5,
            .snap = 0.93,
            .tone1_hz = 224,
            .tone2_hz = 448,
            .tone_decay = 27,
            .noise_decay = 37,
            .snappy = 1.98,
            .drive = 5.1,
            .dur_s = 0.29,
            .lp_hz = 15700,
            .hp_hz = 1800,
        } }, .gain = 0.323 },
        .{ .name = "snare-2", .kind = .snare, .params = .{ .snare = .{
            .seed = 0x7c6,
            .wire_hz = 1830,
            .snap = 0.83,
            .tone1_hz = 183,
            .tone2_hz = 509,
            .tone_decay = 26,
            .noise_decay = 18,
            .snappy = 1.03,
            .flam_s = 0.021,
            .drive = 3.63,
            .dur_s = 0.55,
            .lp_hz = 12600,
            .hp_hz = 975,
        } }, .gain = 0.311, .tune = alt_snare },
        .{ .name = "hihat", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.279, .decay = 16.7, .body_hz = 6440, .air_hz = 8150, .air_mix = 0.63, .metal_scale = 1.38, .plate_hz = 3210, .damping = 213, .air_bloom_hz = 104, .attack_decay = 119, .attack_mix = 0.395 } }, .gain = 0.347 },
        .{ .name = "hat-2", .kind = .hat, .params = .{ .hat = .{ .air_bloom_hz = 131, .dur_s = 0.235, .decay = 37, .body_hz = 3920, .air_hz = 8160, .air_mix = 0.29, .metal_scale = 0.82, .plate_hz = 2360, .damping = 85, .attack_decay = 146, .attack_mix = 0.134 } }, .gain = 0.449, .tune = alt_hat },
        .{ .name = "open", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.559, .decay = 8.1, .body_hz = 9150, .air_hz = 11150, .air_mix = 1.22, .metal_scale = 1.48, .attack_decay = 295, .attack_mix = 0.08 } }, .gain = 0.334 },
        .{ .name = "crash", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.57, .decay = 7.92, .body_hz = 6550, .air_hz = 11640, .air_mix = 0.65, .metal_scale = 1.57, .plate_hz = 2990, .damping = 146, .air_bloom_hz = 62, .attack_decay = 121, .attack_mix = 0.63 } }, .gain = 0.394, .tune = alt_crash },
        .{ .name = "clap", .kind = .clap, .params = .{ .clap = .{
            .spread_s = 0.011,
            .palm_hz = 2290,
            .seed = 0x7c7,
            .lp_hz = 11400,
            .hp_hz = 2260,
            .burst_decay = 221,
            .tail_decay = 34,
            .tail_mix = 1.08,
            .dur_s = 0.172,
        } }, .gain = 0.341 },
        .{ .name = "rim", .kind = .rim, .params = .{ .rim = .{
            .tone1_hz = 1340,
            .tone2_hz = 1830,
            .tone_decay = 73,
            .tone2_decay_mul = 1.14,
            .click_decay = 166,
            .click_mix = 1.06,
            .metal = 1.17,
            .drive = 3.82,
            .dur_s = 0.13,
        } }, .gain = 0.293 },
        .{ .name = "stick", .kind = .rim, .params = .{ .rim = .{
            .tone1_hz = 2200,
            .tone2_hz = 3250,
            .tone_decay = 121,
            .tone2_decay_mul = 1.26,
            .click_decay = 149,
            .click_mix = 1.34,
            .metal = 0.63,
            .drive = 3.25,
            .dur_s = 0.145,
        } }, .gain = 0.351, .tune = alt_stick },
        .{ .name = "tom-1", .kind = .tom, .params = .{ .tom = .{
            .freq_start = 414,
            .freq_end = 182,
            .pitch_decay = 43,
            .dur_s = 0.286,
            .body_decay = 23.7,
            .attack_decay = 157,
            .drive = 4.57,
            .attack_mix = 0.67,
            .upper_mix = 0.12,
            .fm = 4.23,
            .seed = 0x7b1,
        } }, .gain = 0.31 },
        .{ .name = "tom-2", .kind = .tom, .params = .{ .tom = .{
            .freq_start = 266,
            .freq_end = 104,
            .pitch_decay = 36,
            .dur_s = 0.44,
            .body_decay = 16,
            .attack_decay = 131,
            .drive = 4.6,
            .attack_mix = 0.61,
            .upper_mix = 0.17,
            .fm = 2.44,
            .seed = 0x7b2,
        } }, .gain = 0.307 },
        .{ .name = "perc-hi", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 1181, .tone2_hz = 1820, .body_decay = 43, .tone2_decay_mul = 1.35, .slap_decay = 195, .slap_mix = 1.3, .metal = 1.63, .drive = 3.71, .dur_s = 0.179, .seed = 0x7b3 } }, .gain = 0.275 },
        .{ .name = "perc-lo", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 317, .tone2_hz = 839, .body_decay = 31, .tone2_decay_mul = 1.41, .slap_decay = 125, .slap_mix = 1.26, .skin = 0.28, .metal = 1.81, .drive = 3.57, .dur_s = 0.284, .seed = 0x7b4 } }, .gain = 0.287 },
        .{ .name = "screech", .kind = .tom, .params = .{ .tom = .{ .freq_start = 68, .freq_end = 343, .pitch_decay = 7.1, .dur_s = 0.453, .body_decay = 1.63, .attack_decay = 12, .drive = 8.6, .attack_mix = 0.31, .fm = 8.7, .seed = 0x7c4 } }, .gain = 0.134 },
    } },
    // The one kit that does NOT follow the kick/snare/hat layout every other
    // one shares - it has no kick, no snare and no hihat, because a hand
    // percussion set doesn't have them. Pads run low to high instead: the
    // three congas and a slap, bongos, timbales, then the struck wood and
    // the two bells, the shaken and scraped gourds, and a bombo underneath
    // it all. Meant to be layered under another machine, not played on its
    // own.
    //
    // The roster is Cuban throughout. It used to carry an agogo, a cabasa, a
    // tambourine and a surdo - three Brazilian instruments and one generic
    // one, in a kit that calls itself Afro-Cuban - while the section that
    // actually keeps time in Cuban music, the scraped gourd, was missing
    // entirely. Now: two bells rather than one, since Cuban music uses a
    // pair and they are different instruments (the campana is the wide,
    // thick, low one the bongosero picks up for the montuno; the cha-cha
    // bell is the small bright one mounted on the timbales), maracas and a
    // chekere for the shaken gourds, and a guiro for the scraped one.
    //
    // The pitches are the common Afro-Cuban tuning - tumba D3, conga G3,
    // quinto C4, bongos above them, timbales a fourth apart, which is the
    // interval that pair is tuned to. What the first version got wrong was
    // everything above the fundamental: every drum here had its second
    // partial at a perfect fifth, which is a chord, not a drum. A struck
    // circular membrane's next mode is the (1,1) at 1.593x, and it is damped
    // harder than the fundamental, so it dies first - that ratio and that
    // faster decay are most of what separates a drum from a two-note chime.
    // The struck bars work the same way with different numbers: a free bar's
    // second mode sits at 2.76x, which is why claves and woodblocks read as
    // wood rather than as pitched percussion.
    .{
        .name = "percussion",
        .category = "percussion",
        .tags = &.{ "wstudio", "latin", "afro-cuban" },
        .room = 0.105,
        .lowpass_hz = 11000,
        .pads = .{
            // Give the three open tones room to resonate after the hand lifts.
            .{ .name = "tumba", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 147, .tone2_hz = 234, .body_decay = 10.4, .tone2_decay_mul = 1.74, .slap_decay = 119, .slap_mix = 0.79, .skin = 0.61, .drive = 1.37, .dur_s = 0.583, .seed = 0x811 } }, .gain = 0.35 },
            .{ .name = "conga", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 196, .tone2_hz = 312, .body_decay = 14.2, .tone2_decay_mul = 1.98, .slap_decay = 145, .slap_mix = 0.92, .skin = 0.69, .drive = 1.41, .dur_s = 0.462, .seed = 0x812 } }, .gain = 0.371 },
            .{ .name = "quinto", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 262, .tone2_hz = 417, .body_decay = 16.7, .tone2_decay_mul = 2.31, .slap_decay = 151, .slap_mix = 1.15, .skin = 0.82, .drive = 1.63, .dur_s = 0.387, .seed = 0x813 } }, .gain = 0.342 },
            // Same drum as the quinto, struck at the edge with a cupped hand:
            // the head is choked, so the tone barely speaks and the crack
            // carries it. That crack is the reason the drum can be heard over
            // a band at all.
            .{ .name = "slap", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 262, .tone2_hz = 417, .body_decay = 73, .tone2_decay_mul = 2.44, .slap_decay = 187, .slap_mix = 2.04, .skin = 1.07, .drive = 2.13, .dur_s = 0.127, .seed = 0x814 } }, .gain = 0.376 },
            // Bongos are small, high and quick - the hembra sits around E4
            // and the macho around B4, and neither rings anywhere near as
            // long as a conga.
            .{ .name = "bongo-lo", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 330, .tone2_hz = 526, .body_decay = 22.3, .tone2_decay_mul = 2.28, .slap_decay = 220, .slap_mix = 1.01, .skin = 0.72, .drive = 1.51, .dur_s = 0.273, .seed = 0x815 } }, .gain = 0.337 },
            .{ .name = "bongo-hi", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 494, .tone2_hz = 787, .body_decay = 39.3, .tone2_decay_mul = 2.63, .slap_decay = 249, .slap_mix = 1.09, .skin = 0.86, .drive = 1.88, .dur_s = 0.171, .seed = 0x816 } }, .gain = 0.367 },
            // Timbales are the odd pair here: a thin, high-tension head on a
            // metal shell, so the shell rings with the head instead of
            // swallowing it. They keep the fourth between them and hold their
            // upper partial far longer than a hide drum does.
            .{ .name = "timbale-lo", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 186, .tone2_hz = 296, .body_decay = 6.9, .tone2_decay_mul = 1.67, .slap_decay = 99, .slap_mix = 1.62, .skin = 0.76, .metal = 1.09, .drive = 1.66, .dur_s = 0.813, .seed = 0x817 } }, .gain = 0.285 },
            .{ .name = "timbale-hi", .kind = .perc, .params = .{ .perc = .{ .tone1_hz = 248, .tone2_hz = 395, .body_decay = 10.4, .tone2_decay_mul = 1.19, .slap_decay = 103, .slap_mix = 2.97, .skin = 0.77, .metal = 2.48, .drive = 2.06, .dur_s = 0.636, .seed = 0x818 } }, .gain = 0.269 },
            .{ .name = "clave", .kind = .rim, .params = .{ .rim = .{ .tone1_hz = 1840, .tone2_hz = 5078, .tone_decay = 43, .tone2_decay_mul = 3.24, .click_decay = 417, .click_mix = 1.13, .drive = 1.43, .dur_s = 0.183 } }, .gain = 0.287 },
            // A slit block is hollower and lower than a clave and damped by
            // the hand that holds it, so the same bar ratio over a shorter
            // ring.
            .{ .name = "woodblock", .kind = .rim, .params = .{ .rim = .{ .tone1_hz = 839, .tone2_hz = 2316, .tone_decay = 78, .tone2_decay_mul = 2.3, .click_decay = 245, .click_mix = 1.52, .rebound_s = 0.013, .drive = 1.4, .dur_s = 0.123 } }, .gain = 0.428 },
            // A short, bright chacha and the lower open campana.
            .{ .name = "chacha", .kind = .rim, .params = .{ .rim = .{ .tone1_hz = 587, .tone2_hz = 845, .tone_decay = 23.5, .tone2_decay_mul = 1.35, .click_decay = 218, .click_mix = 1.04, .metal = 1.53, .drive = 1.81, .dur_s = 0.323 } }, .gain = 0.317 },
            .{ .name = "campana", .kind = .rim, .params = .{ .rim = .{ .tone1_hz = 440, .tone2_hz = 632, .tone_decay = 9.9, .tone2_decay_mul = 1.1, .click_decay = 215, .click_mix = 1.3, .metal = 1.76, .drive = 1.46, .dur_s = 0.61 } }, .gain = 0.249 },
            // Sparse random bead impacts, not a continuous cymbal wash.
            .{ .name = "maracas", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.255, .decay = 17, .air_hz = 6710, .air_mix = 0.97, .plate_hz = 3810, .damping = 1050, .collision_hz = 1280, .air_bloom_hz = 62 } }, .gain = 0.32 },
            .{ .name = "chekere", .kind = .hat, .params = .{ .hat = .{ .dur_s = 0.5, .decay = 10.4, .air_hz = 3810, .air_mix = 0.72, .plate_hz = 1320, .damping = 630, .collision_hz = 381, .air_bloom_hz = 44 } }, .gain = 0.429 },
            // The scraper excites a lower, hollow resonance on each ridge.
            .{ .name = "guiro", .kind = .hat, .params = .{ .hat = .{ .attack_mix = 0.216, .attack_decay = 382, .dur_s = 0.288, .decay = 0.21, .air_hz = 6770, .air_mix = 0.315, .plate_hz = 1740, .damping = 424, .ratchet_hz = 102 } }, .gain = 0.413 },
            // The bass drum's soft beater leaves the low head ringing.
            .{ .name = "bombo", .kind = .tom, .params = .{ .tom = .{ .freq_start = 106, .freq_end = 68, .pitch_decay = 31, .dur_s = 0.911, .body_decay = 6.2, .attack_decay = 86, .drive = 1.34, .attack_mix = 0.43, .upper_mix = 0.61, .seed = 0x819 } }, .gain = 0.364 },
        },
    },
};

/// Look a factory kit up by name, or null if there is no such flavour.
pub fn byName(name: []const u8) ?*const KitVariant {
    const current_name = if (std.mem.eql(u8, name, "default")) "digital" else name;
    for (&variants) |*v| {
        if (std.mem.eql(u8, v.name, current_name)) return v;
    }
    return null;
}

pub const Hit = struct {
    kit: *const KitVariant,
    index: u4,
    name: []const u8,

    pub fn render(self: Hit, allocator: std.mem.Allocator, sr: u32) !pad_mod.Pad {
        const slot = &self.kit.pads[self.index];
        const kind = slot.kind orelse return error.EmptySlot;
        return .{
            .samples = try self.kit.render(kind, slot.params, allocator, sr),
            .name = pad_mod.fixedName(pad_mod.Pad.name_len, self.name),
            .gain = slot.gain,
            .pitch_semitones = slot.tune.pitch,
            .end_norm = slot.tune.end,
            .stretch_ratio = slot.tune.stretch,
            .filter = slot.tune.filter,
            .retrig = true,
        };
    }

    pub fn chokeGroup(self: Hit) u8 {
        // Both closed articulations stop the open hat. Percussion uses
        // the same indices for bongos and timbales.
        const kind = self.kit.pads[self.index].kind;
        return if (self.index >= 4 and self.index <= 6 and (kind == .hat or kind == .chip)) 1 else 0;
    }
};

/// Keep names in kit order for the picker. Only the selected hit needs audio.
pub const hits = blk: {
    @setEvalBranchQuota(10_000);
    var list: [variants.len * variants[0].pads.len]Hit = undefined;
    var n: usize = 0;
    for (&variants) |*kit| {
        for (&kit.pads, 0..) |*slot, i| {
            if (slot.kind == null) continue;
            const name = kit.name ++ "-" ++ slot.name;
            if (name.len > pad_mod.Pad.name_len) @compileError("pad name too long: " ++ name);
            list[n] = .{ .kit = kit, .index = @intCast(i), .name = name };
            n += 1;
        }
    }
    break :blk list[0..n].*;
};

// ---------------------------------------------------------------------------
// Tests

test "drum resonances keep similar energy across sample rates and drop out above Nyquist" {
    for ([_]u32{ 22_050, 44_100, 48_000, 96_000 }) |sr| {
        const rate: f32 = @floatFromInt(sr);
        for ([_]f32{ 800, 4090, 13292 }, [_]f32{ 470, 150, 360 }) |hz, decay| {
            var mode = Resonator.init(hz, decay, rate);
            var energy: f32 = 0;
            for (0..sr / 10) |i| {
                const y = mode.tick(if (i == 0) 1 else 0);
                energy += y * y;
            }
            if (hz >= rate / 2) {
                try std.testing.expectEqual(@as(f32, 0), energy);
            } else {
                try std.testing.expectApproxEqAbs(@as(f32, 1), energy, 0.08);
            }
        }
    }
}

test "hardcore drum kicks retain upper harmonics after the click and pitch drop" {
    const kit = byName("hardcore").?;
    for (kit.pads[0..2]) |pad| {
        const samples = try kit.render(.kick, pad.params, std.testing.allocator, 48_000);
        defer std.testing.allocator.free(samples);
        var highpass: OnePole = .{};
        const alpha = cutoffAlpha(650, 48_000);
        var highs: f32 = 0;
        var total: f32 = 0;
        for (samples[0..7200], 0..) |sample, i| {
            const high = highpass.hp(sample, alpha);
            if (i < 4800) continue;
            highs += high * high;
            total += sample * sample;
        }
        try std.testing.expect(highs > 0.04 * total);
    }
}

test "default drum kit name remains a load alias for digital" {
    try std.testing.expectEqualStrings("digital", byName("default").?.name);
}

test "factory pads have distinct sources before sampler tuning" {
    for (variants) |variant| {
        for (variant.pads, 0..) |a, i| {
            const kind = a.kind orelse continue;
            for (variant.pads[i + 1 ..]) |b| {
                if (b.kind != kind) continue;
                errdefer std.debug.print("{s}: {s} and {s}\n", .{ variant.name, a.name, b.name });
                try std.testing.expect(!std.meta.eql(a.params, b.params));
            }
        }
    }
}

test "every kit variant's pads produce audible, finite output" {
    for (variants) |variant| {
        for (variant.pads) |slot| {
            const kind = slot.kind orelse continue; // empty slot (the "init" kit)
            const buf = try variant.render(kind, slot.params, std.testing.allocator, 48_000);
            defer std.testing.allocator.free(buf);
            try std.testing.expect(buf.len > 0);
            var peak: f32 = 0;
            for (buf) |s| {
                try std.testing.expect(std.math.isFinite(s));
                peak = @max(peak, @abs(s));
            }
            try std.testing.expect(peak > 0.05);
            try std.testing.expect(peak <= 1.0); // never clips the pad buffer
        }
    }
}

test "every crash strikes harder than the same crash without its stick hit" {
    const rms = struct {
        fn f(w: []const f32) f32 {
            var sum: f32 = 0;
            for (w) |s| sum += s * s;
            return @sqrt(sum / @as(f32, @floatFromInt(w.len)));
        }
        /// Strike (first 10 ms) over wash (100-200 ms) - what "has a transient"
        /// means in numbers.
        fn ratio(buf: []const f32) f32 {
            return f(buf[0..4_800]) / f(buf[48_000..96_000]);
        }
    };
    for (variants) |v| {
        for (v.pads) |slot| {
            if (slot.kind != .hat or !std.mem.eql(u8, slot.name, "crash")) continue;
            // 480 kHz so even the shortest crash (0.44 s) outruns the windows.
            const hit = try v.render(.hat, slot.params, std.testing.allocator, 480_000);
            defer std.testing.allocator.free(hit);
            var flat_params = slot.params;
            flat_params.hat.attack_mix = 0;
            const flat = try v.render(.hat, flat_params, std.testing.allocator, 480_000);
            defer std.testing.allocator.free(flat);
            // Most kits gain 1.5-1.9x here. The chiptune kit no longer takes
            // part: its crash is a `.chip` noise pad, which has no separate
            // stick layer to compare against because the chip has no way to
            // strike one channel with two envelopes.
            try std.testing.expect(rms.ratio(hit) > rms.ratio(flat) * 1.2);
        }
    }
}

test "a chip pad emits only the levels a chip has" {
    // A two-level source times a 4-bit volume is at most 31 distinct sample
    // values, however long the hit runs. Anything smooth on this path - a
    // filter, a fade, an interpolated envelope - multiplies that count
    // immediately, which is why it is worth measuring: the quantisation is
    // the sound, not an artifact of it.
    for (variants) |v| {
        for (v.pads) |slot| {
            if (slot.kind != .chip) continue;
            const p = slot.params.chip;
            // The triangle has sixteen levels of its own and a mixed-in noise
            // channel adds a second source, so neither is a two-level pad.
            if (p.source == .triangle or p.noise_mix > 0.0) continue;
            const buf = try genSlot(.chip, slot.params, std.testing.allocator, 48_000);
            defer std.testing.allocator.free(buf);
            // Everything but the 5 ms anti-click ramp every pad ends with,
            // which is a fade and therefore continuous by construction.
            const body = buf[0 .. buf.len - @min(buf.len, 240)];
            var seen: [64]f32 = undefined;
            var n: usize = 0;
            for (body) |s| {
                const known = for (seen[0..n]) |q| {
                    if (q == s) break true;
                } else false;
                if (known) continue;
                try std.testing.expect(n < seen.len);
                seen[n] = s;
                n += 1;
            }
            try std.testing.expect(n <= 31);
        }
    }
}

test "the noise register runs the two sequence lengths the hardware has" {
    // 32767 steps in normal mode and 93 in short mode. The 93 is the whole
    // reason short mode exists here: a sequence that short repeats inside a
    // millisecond, so it reads as a pitch rather than as noise, and that is
    // what a chip snare's buzz is.
    inline for (.{ .{ false, 32767 }, .{ true, 93 } }) |case| {
        var reg: Lfsr = .{ .short = case[0] };
        const start = reg.reg;
        var steps: usize = 0;
        while (steps < case[1]) : (steps += 1) _ = reg.next();
        try std.testing.expectEqual(start, reg.reg);
    }
}

test "short chip noise patterns are balanced over a cycle" {
    for (byName("chiptune").?.pads) |slot| {
        if (slot.kind != .chip or !slot.params.chip.short) continue;
        var noise: Lfsr = .{ .reg = slot.params.chip.seed, .short = true };
        var bias: f32 = 0;
        for (0..93) |_| bias += noise.next();
        try std.testing.expect(@abs(bias / 93) < 0.05);
    }
}

test "the percussion kit's partials are the ones its instruments have" {
    // The numbers this kit was rebuilt on: a struck circular membrane's next
    // mode after the fundamental is the (1,1) at 1.593x, and a free bar's is
    // at 2.76x. Both are easy to "tidy" back into a musical interval by
    // someone reading the table later, and a perfect fifth is exactly what
    // was wrong with the first version of these pads.
    const v = byName("percussion").?;
    var membranes: usize = 0;
    var bars: usize = 0;
    for (v.pads) |slot| {
        switch (slot.kind orelse continue) {
            .perc => {
                const p = slot.params.perc;
                try std.testing.expectApproxEqRel(@as(f32, 1.593), p.tone2_hz / p.tone1_hz, 0.01);
                membranes += 1;
            },
            .rim => {
                // The bells are struck metal, not bars: inharmonic partials
                // that both ring, which is why they are exempt here.
                if (std.mem.eql(u8, slot.name, "chacha") or std.mem.eql(u8, slot.name, "campana")) continue;
                const p = slot.params.rim;
                try std.testing.expectApproxEqRel(@as(f32, 2.76), p.tone2_hz / p.tone1_hz, 0.01);
                bars += 1;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 8), membranes); // 3 congas + slap + 2 bongos + 2 timbales
    try std.testing.expectEqual(@as(usize, 2), bars); // clave, woodblock
}

test "the guiro uses regular teeth and shaken gourds use random collisions" {
    // What separates a scrape from a shake: the pua crosses one ridge at a
    // time, so the sound is separate strikes at the rate of the ridges, while
    // maracas and a chekere are a single burst of beads. Without the ratchet
    // the guiro is just a long shaker, which is what it used to be.
    const v = byName("percussion").?;
    const bursts = struct {
        fn count(buf: []const f32) usize {
            const win = 240; // 5 ms
            var n: usize = 0;
            var prev: f32 = 0;
            var rising = false;
            var i: usize = 0;
            while (i + win < buf.len) : (i += win) {
                var m: f32 = 0;
                for (buf[i .. i + win]) |x| m = @max(m, @abs(x));
                if (m > prev * 1.3 and m > 0.05) rising = true;
                if (rising and m < prev * 0.77) {
                    n += 1;
                    rising = false;
                }
                prev = m;
            }
            return n;
        }
    };
    for (v.pads) |slot| {
        const kind = slot.kind orelse continue;
        const scraped = std.mem.eql(u8, slot.name, "guiro");
        const shaken = std.mem.eql(u8, slot.name, "maracas") or std.mem.eql(u8, slot.name, "chekere");
        if (!scraped and !shaken) continue;
        const buf = try genSlot(kind, slot.params, std.testing.allocator, 48_000);
        defer std.testing.allocator.free(buf);
        if (scraped) {
            try std.testing.expect(slot.params.hat.ratchet_hz > 0.0);
            try std.testing.expectEqual(@as(f32, 0.0), slot.params.hat.collision_hz);
            try std.testing.expect(bursts.count(buf) > 15);
        } else {
            try std.testing.expectEqual(@as(f32, 0.0), slot.params.hat.ratchet_hz);
            try std.testing.expect(slot.params.hat.collision_hz > 0.0);
            var continuous = slot.params;
            continuous.hat.collision_hz = 0.0;
            const flat = try genSlot(kind, continuous, std.testing.allocator, 48_000);
            defer std.testing.allocator.free(flat);
            try std.testing.expect(!std.mem.eql(f32, buf, flat));
        }
    }
}

test "no pad is cut off while it is still sounding" {
    // Every generator stops at its `dur_s` whether the sound has finished or
    // not, and a buffer that ends at a fifth of its own peak is a step, i.e.
    // a click. `fadeOut` removes the step; this checks the other half, that
    // the tail being faded is already quiet enough that the fade is not
    // audibly chopping the drum short.
    for (variants) |v| {
        for (v.pads) |slot| {
            const kind = slot.kind orelse continue;
            // The three deliberate stops: a scrape ends when the pua leaves
            // the gourd, and the screech and the dive are effects that end
            // where they are cut off rather than decaying.
            if (std.mem.eql(u8, slot.name, "guiro") or std.mem.eql(u8, slot.name, "screech") or
                std.mem.eql(u8, slot.name, "dive") or std.mem.eql(u8, slot.name, "zap")) continue;
            const buf = try v.render(kind, slot.params, std.testing.allocator, 48_000);
            defer std.testing.allocator.free(buf);
            errdefer std.debug.print("{s}/{s}\n", .{ v.name, slot.name });
            const fade = 240;
            if (buf.len < fade + 480) continue;
            var peak: f32 = 0;
            for (buf) |s| peak = @max(peak, @abs(s));
            var tail: f32 = 0;
            for (buf[buf.len - fade - 480 .. buf.len - fade]) |s| tail = @max(tail, @abs(s));
            // -20 dB. Not a target - a floor: the pads this caught were
            // ending at -11 to -19 dB, which is a fifth of full level and
            // plainly audible. Most of the library now lands under -28.
            try std.testing.expect(tail <= peak * 0.1);
        }
    }
}

test "digital snares contrast a tight body with a bright gated tail" {
    const kit = byName("digital").?;
    var late: [2]f32 = undefined;
    var bright: [2]f32 = undefined;
    for (kit.pads[2..4], 0..) |slot, i| {
        const buf = try kit.render(.snare, slot.params, std.testing.allocator, 48_000);
        defer std.testing.allocator.free(buf);
        var total: f32 = 0;
        var tail: f32 = 0;
        var highs: f32 = 0;
        var hp: OnePole = .{};
        for (buf, 0..) |sample, frame| {
            const high = hp.hp(sample, cutoffAlpha(2500, 48_000));
            highs += high * high;
            total += sample * sample;
            if (frame >= 3600) tail += sample * sample; // 75 ms
        }
        late[i] = tail / total;
        bright[i] = highs / total;
    }
    try std.testing.expect(late[1] > 2 * late[0]);
    try std.testing.expect(bright[1] > 1.5 * bright[0]);
}

test "citypop gated snare holds a wash then closes sharply" {
    const v = byName("citypop").?;
    const slot = v.pads[15];
    const hit = try v.render(.snare, slot.params, std.testing.allocator, 48000);
    defer std.testing.allocator.free(hit);
    var before: f32 = 0;
    var after: f32 = 0;
    for (hit[7680..9120], hit[10560..12000]) |a, b| {
        before += a * a;
        after += b * b;
    }
    try std.testing.expect(before > 1 and after < before * 0.01);
}
