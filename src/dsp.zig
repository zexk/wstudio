pub const device = @import("dsp/device.zig");
pub const synth_math = @import("dsp/synth_math.zig");
pub const fx_mod = @import("dsp/fx_mod.zig");
pub const Device = device.Device;
pub const Event = device.Event;

pub const synth = @import("dsp/synth.zig");
pub const PolySynth = synth.PolySynth;
pub const wavetable = @import("dsp/wavetable.zig");
pub const synth_presets = @import("dsp/synth_presets.zig");
pub const StereoDelay = @import("dsp/delay.zig").StereoDelay;
pub const Reverb = @import("dsp/reverb.zig").Reverb;
pub const Compressor = @import("dsp/compressor.zig").Compressor;
pub const crossover = @import("dsp/crossover.zig");
pub const CrossoverFx = @import("dsp/crossover_fx.zig").CrossoverFx;
pub const multiband_comp = @import("dsp/multiband_comp.zig");
pub const MultibandComp = multiband_comp.MultibandComp;
pub const Ott = @import("dsp/ott.zig").Ott;
pub const limiter = @import("dsp/limiter.zig");
pub const Limiter = limiter.Limiter;
pub const Filter = @import("dsp/filter.zig").Filter;
pub const Utility = @import("dsp/utility.zig").Utility;
pub const StereoWidth = @import("dsp/stereo_width.zig").StereoWidth;
pub const AutoPan = @import("dsp/auto_pan.zig").AutoPan;
pub const TransientShaper = @import("dsp/transient_shaper.zig").TransientShaper;
pub const detector = @import("dsp/detector.zig");
pub const Expander = @import("dsp/expander.zig").Expander;
pub const expander = @import("dsp/expander.zig");
pub const Clipper = @import("dsp/clipper.zig").Clipper;
pub const clipper = @import("dsp/clipper.zig");
pub const Gate = @import("dsp/gate.zig").Gate;
pub const gate = @import("dsp/gate.zig");
pub const amp = @import("dsp/amp.zig");
pub const Saturator = @import("dsp/saturator.zig").Saturator;
pub const saturator = @import("dsp/saturator.zig");
pub const Crusher = @import("dsp/crusher.zig").Crusher;
pub const Chorus = @import("dsp/chorus.zig").Chorus;
pub const chorus = @import("dsp/chorus.zig");
pub const Phaser = @import("dsp/phaser.zig").Phaser;
pub const Flanger = @import("dsp/flanger.zig").Flanger;
pub const Tape = @import("dsp/tape.zig").Tape;
pub const FreqShifter = @import("dsp/freq_shift.zig").FreqShifter;
pub const PitchShift = @import("dsp/pitch_shift.zig").PitchShift;
pub const DrumMachine = @import("dsp/drum_sampler.zig").DrumMachine;
pub const Pad = @import("dsp/pad.zig").Pad;
pub const pad = @import("dsp/pad.zig");
pub const lfo = @import("dsp/lfo.zig");
pub const Sampler = @import("dsp/sampler.zig").Sampler;
pub const pitch = @import("dsp/pitch.zig");
pub const tempo = @import("dsp/tempo.zig");
pub const onset = @import("dsp/onset.zig");
pub const drum_kit = @import("dsp/drum_kit.zig");
pub const Slicer = @import("dsp/slicer.zig").Slicer;
pub const clap = @import("clap/plugin.zig");
pub const ClapPlugin = clap.ClapPlugin;
pub const clap_scan = @import("clap/scan.zig");
pub const soundfont = @import("dsp/soundfont.zig");
pub const SoundFont = soundfont.SoundFont;
pub const sfz = @import("dsp/sfz.zig");
pub const audio_file = @import("core/audio_file.zig");
pub const builtin_library = @import("dsp/builtin_library.zig");
pub const soundfont_player = @import("dsp/soundfont_player.zig");
pub const SoundfontPlayer = soundfont_player.SoundfontPlayer;

pub const pattern = @import("dsp/pattern.zig");
pub const PatternPlayer = pattern.PatternPlayer;

pub const automation = @import("dsp/automation.zig");
pub const tuning = @import("dsp/tuning.zig");
pub const controller = @import("dsp/controller.zig");
pub const Tuning = tuning.Tuning;
pub const AutomationPoint = automation.AutomationPoint;
pub const AutomationCurve = automation.AutomationCurve;

pub const fft = @import("dsp/fft.zig");
pub const SpectrumAnalyzer = @import("dsp/spectrum.zig").SpectrumAnalyzer;
pub const spectrum = @import("dsp/spectrum.zig");
pub const ParametricEq = @import("dsp/eq.zig").ParametricEq;
pub const eq = @import("dsp/eq.zig");
pub const meter = @import("dsp/meter.zig");
pub const StereoCorrelation = meter.StereoCorrelation;
pub const LoudnessMeter = meter.LoudnessMeter;

pub const fx_params = @import("dsp/fx_params.zig");
pub const fx_meta = @import("dsp/fx_meta.zig");

const std = @import("std");

test {
    std.testing.refAllDecls(@This());
    _ = @import("dsp/step_grid_ops.zig");
}
