const std = @import("std");
const builtin = @import("builtin");
const zgui = @import("zgui");
const ws = @import("wstudio");
const config_mod = @import("../config.zig");

pub fn rgb(value: u24) [4]f32 {
    return .{
        @as(f32, @floatFromInt(value >> 16)) / 255.0,
        @as(f32, @floatFromInt(value >> 8 & 0xff)) / 255.0,
        @as(f32, @floatFromInt(value & 0xff)) / 255.0,
        1.0,
    };
}

pub fn color(rgba: [4]f32) u32 {
    // Draw-list primitives bypass ImGui's disabled and group opacity.
    var tinted = rgba;
    tinted[3] *= zgui.getStyle().alpha;
    return zgui.colorConvertFloat4ToU32(tinted);
}

pub const Palette = struct {
    light: bool = false,
    bg0: [4]f32,
    bg1: [4]f32,
    bg2: [4]f32,
    bg3: [4]f32,
    bg4: [4]f32,
    bg5: [4]f32,
    fg0: [4]f32,
    fg1: [4]f32,
    fg2: [4]f32,
    fg3: [4]f32,
    line: [4]f32,
    line_soft: [4]f32,
    focus: [4]f32,
    focus_soft: [4]f32,
    track_cursor: [4]f32,
    modulation: [4]f32,
    danger: [4]f32,
    rhythm: [4]f32,
    audio: [4]f32,
    routing: [4]f32,
    tracks: [16][4]f32,
};

/// Renders a shared hex identity (src/theme_identity.zig, also read by the
/// TUI's OSC theming) into the float RGBA this panel skin draws with - the
/// hex tables live in one place so the GUI and TUI can't drift into two
/// different ideas of what "patina" or "umbra" look like.
fn fromIdentity(id: ws.theme_identity.Identity) Palette {
    var tracks: [16][4]f32 = undefined;
    for (id.tracks, 0..) |track, i| tracks[i] = rgb(track);
    return .{
        .light = id.light,
        .bg0 = rgb(id.bg0),
        .bg1 = rgb(id.bg1),
        .bg2 = rgb(id.bg2),
        .bg3 = rgb(id.bg3),
        .bg4 = rgb(id.bg4),
        .bg5 = rgb(id.bg5),
        .fg0 = rgb(id.fg0),
        .fg1 = rgb(id.fg1),
        .fg2 = rgb(id.fg2),
        .fg3 = rgb(id.fg3),
        .line = rgb(id.line),
        .line_soft = rgb(id.line_soft),
        .focus = rgb(id.focus),
        .focus_soft = rgb(id.focus_soft),
        .track_cursor = rgb(id.track_cursor),
        .modulation = rgb(id.modulation),
        .danger = rgb(id.danger),
        .rhythm = rgb(id.rhythm),
        .audio = rgb(id.audio),
        .routing = rgb(id.blue),
        .tracks = tracks,
    };
}

const patina_colors: Palette = fromIdentity(ws.theme_identity.patina);
/// The active palette. Every draw site reads through this (via each file's
/// `const theme = &style.palette;` alias), so selection at startup
/// re-skins the whole GUI. Mutated once, before the first frame.
pub var palette: Palette = patina_colors;

/// Semantic type sizes. `gui_font_size` remains the one user setting; ImGui
/// rasterizes this font at each requested size from that shared base.
pub const FontRole = enum { caption, body, heading, display };
pub var font_size: f32 = 17;

pub fn pushFont(role: FontRole) void {
    const scale: f32 = switch (role) {
        .caption => 0.8,
        .body => 1.0,
        .heading => 1.2,
        .display => 1.4,
    };
    zgui.pushFont(null, font_size * scale);
}

pub fn popFont() void {
    zgui.popFont();
}

/// Vertical pixels of mouse travel to sweep a knob/envelope-node drag across
/// its full range - `wstudio.o.gui_knob_drag_pixels`/`gui_envelope_drag_pixels`.
/// Live-settable (unlike `palette`, which only changes on `:colorscheme`),
/// applied by `gui.zig` at startup and on `:reload-config`.
pub var knob_drag_pixels: f32 = 180.0;
pub var envelope_drag_pixels: f32 = 140.0;

/// Pixel height of one piano-roll key row - the GUI's vertical zoom,
/// `wstudio.o.gui_piano_row_height`. Same live-settable treatment.
pub var piano_row_height: f32 = 18.0;

/// Master-meter peak-hold fall rate in dB/s - `wstudio.o.gui_meter_decay_db_s`.
pub var meter_decay_db_per_s: f32 = 24.0;

/// This frame's accumulated vertical scroll-wheel delta, positive = away
/// from the user (scroll up). zgui exposes no getter for ImGui's own
/// `io.MouseWheel` (only the setter side, `zgui.io.addMouseWheelEvent`, for
/// feeding events in) - so `gui.zig`'s GLFW scroll callback stashes its own
/// copy here for widgets to read. Unclaimed input is forwarded to ImGui after
/// drawing, preventing one wheel event from changing a control and scrolling
/// its parent onto a different control at the same screen position.
pub var wheel_delta: f32 = 0;
pub var wheel_x_delta: f32 = 0;
pub var wheel_consumed: bool = false;

/// Platform shortcut modifier for mouse gestures: Command on macOS, Ctrl
/// elsewhere. Keyboard modal chords stay literal Ctrl bindings.
pub fn modDown() bool {
    return zgui.isKeyDown(if (builtin.os.tag == .macos) .mod_super else .mod_ctrl);
}

test "every theme exposes full base16 track rotation" {
    for (std.meta.tags(ws.theme_identity.Name)) |name| {
        const theme = fromIdentity(ws.theme_identity.get(name).*);
        try std.testing.expectEqual(@as(usize, 16), theme.tracks.len);
    }
}

test "runtime identity selection updates the generic palette" {
    var identity = ws.theme_identity.patina;
    identity.focus = 0x123456;
    selectIdentity(identity);
    try std.testing.expectEqual(rgb(0x123456), palette.focus);
    selectIdentity(ws.theme_identity.patina);
}

pub fn selectIdentity(identity: ws.theme_identity.Identity) void {
    palette = fromIdentity(identity);
}

pub fn mixColor(a: [4]f32, b: [4]f32, amount: f32) [4]f32 {
    return .{
        a[0] + (b[0] - a[0]) * amount,
        a[1] + (b[1] - a[1]) * amount,
        a[2] + (b[2] - a[2]) * amount,
        a[3] + (b[3] - a[3]) * amount,
    };
}

pub fn trackColor(index: u8) [4]f32 {
    if (index == 0 or index > palette.tracks.len) return palette.fg3;
    return palette.tracks[index - 1];
}

/// WCAG 2.x relative luminance: channels linearized first, which is what
/// makes the ratio below track legibility rather than raw signal level.
fn luminance(c: [4]f32) f32 {
    const weights = [3]f32{ 0.2126, 0.7152, 0.0722 };
    var sum: f32 = 0;
    for (weights, 0..) |weight, i| {
        sum += weight * (if (c[i] <= 0.04045) c[i] / 12.92 else std.math.pow(f32, (c[i] + 0.055) / 1.055, 2.4));
    }
    return sum;
}

fn contrast(a: [4]f32, b: [4]f32) f32 {
    const la = luminance(a);
    const lb = luminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

/// Text color for a label drawn directly on `bg` (a track swatch or other
/// arbitrary accent fill, not the normal page background) - picks whichever
/// of this theme's two extremes actually contrasts. Which of `bg0`/`fg0` is
/// the literal-dark tone flips with `palette.light`, so rather than undo that
/// flip and compare against a brightness threshold, just measure both: the
/// winner is the same in either polarity, and a mid-tone fill (a softened
/// track row, say) stops being handed the ink that merely looks likelier.
pub fn legibleOn(bg: [4]f32) [4]f32 {
    return if (contrast(palette.bg0, bg) >= contrast(palette.fg0, bg)) palette.bg0 else palette.fg0;
}

/// One accent per FX family, shared by the rack slots and the picker cards
/// so a unit keeps its color from browse to edit.
pub fn fxKindAccent(kind: ws.FxKind) [4]f32 {
    return switch (kind) {
        .gate, .comp, .sidechain, .mb_comp, .ott, .limiter, .transient_shaper, .expander, .clipper => palette.routing,
        .eq, .filter, .crossover, .utility, .stereo_width => palette.rhythm,
        .sat, .amp, .crush, .tape => palette.modulation,
        .chorus, .flanger, .phaser, .freq_shift, .pitch_shift, .auto_pan => palette.focus,
        .delay, .reverb => palette.audio,
        .clap, .vst3 => palette.focus,
    };
}

/// The corner radii `setTheme` resolved from `wstudio.o.gui_panel_border`,
/// for chrome that is painted by hand. A draw-list call can't consult
/// global ImGui style, so a hand-drawn panel or row that hardcodes its
/// `.rounding` silently ignores the setting. `panel_rounding` is for the
/// large backgrounds (panels, canvases, plots, popups), `item_rounding` for
/// the small ones (rows, badges, chips, cards, meter bars, outlines).
/// Only musical content blocks - piano-roll notes, step-grid hits,
/// arrangement clips - and knobs keep their own radius: those are shapes,
/// not chrome, so the border setting does not reach them.
pub var panel_rounding: f32 = 0;
pub var item_rounding: f32 = 0;

/// Spacing scale. Every gap in hand-laid chrome is one of these steps;
/// odd one-off offsets are what make a layout look assembled by hand.
pub const space_xs: f32 = 4;
pub const space_sm: f32 = 8;
pub const space_md: f32 = 16;

/// `wstudio.o.gui_panel_border`: square (0) or rounded corners for ImGui's
/// own chrome, plus the two `*_rounding` vars above for hand-drawn panels.
pub fn setTheme(border: config_mod.PanelBorder) void {
    const style = zgui.getStyle();
    const rounding: f32 = if (border == .rounded) 6 else 0;
    if (palette.light) zgui.styleColorsLight(style) else zgui.styleColorsDark(style);
    style.setColor(.text, palette.fg0);
    style.setColor(.text_disabled, mixColor(palette.fg3, palette.bg2, 0.22));
    style.setColor(.window_bg, palette.bg1);
    style.setColor(.child_bg, palette.bg1);
    style.setColor(.popup_bg, palette.bg2);
    style.setColor(.border, palette.line);
    style.setColor(.border_shadow, .{ 0, 0, 0, 0 });
    style.setColor(.frame_bg, palette.bg2);
    style.setColor(.frame_bg_hovered, palette.bg3);
    style.setColor(.frame_bg_active, palette.bg4);
    style.setColor(.title_bg, palette.bg0);
    style.setColor(.title_bg_active, palette.bg2);
    style.setColor(.title_bg_collapsed, palette.bg0);
    style.setColor(.menu_bar_bg, palette.bg2);
    style.setColor(.scrollbar_bg, palette.bg0);
    style.setColor(.scrollbar_grab, palette.bg4);
    style.setColor(.scrollbar_grab_hovered, palette.bg5);
    style.setColor(.scrollbar_grab_active, palette.focus_soft);
    style.setColor(.check_mark, palette.modulation);
    style.setColor(.slider_grab, palette.focus_soft);
    style.setColor(.slider_grab_active, palette.focus);
    style.setColor(.button, palette.bg3);
    style.setColor(.button_hovered, palette.bg4);
    style.setColor(.button_active, palette.focus_soft);
    style.setColor(.header, palette.bg3);
    style.setColor(.header_hovered, palette.bg4);
    style.setColor(.header_active, palette.focus_soft);
    style.setColor(.separator, palette.line);
    style.setColor(.separator_hovered, palette.focus_soft);
    style.setColor(.separator_active, palette.focus);
    style.setColor(.plot_lines, palette.audio);
    style.setColor(.plot_lines_hovered, palette.modulation);
    style.setColor(.plot_histogram, palette.focus);
    style.setColor(.plot_histogram_hovered, palette.modulation);
    style.setColor(.table_header_bg, palette.bg2);
    style.setColor(.table_border_strong, palette.bg5);
    style.setColor(.table_border_light, palette.line);
    style.setColor(.table_row_bg_alt, .{ palette.bg2[0], palette.bg2[1], palette.bg2[2], 0.45 });
    style.setColor(.text_selected_bg, .{ palette.focus[0], palette.focus[1], palette.focus[2], 0.35 });
    style.setColor(.nav_cursor, palette.focus);
    style.setColor(.modal_window_dim_bg, .{ palette.bg0[0], palette.bg0[1], palette.bg0[2], 0.78 });
    // The app fills the OS window with four edge-to-edge panes (transport,
    // workspace, status, prompt); ImGui's default 1px window border draws a
    // hairline frame around each of them, which reads as one stray border
    // around the whole application. The OS decoration is the only outer
    // border. Child borders stay - those are real section dividers.
    style.window_border_size = 0;
    style.window_rounding = rounding;
    style.child_rounding = rounding;
    style.popup_rounding = rounding;
    style.tab_rounding = rounding;
    style.frame_rounding = if (border == .rounded) 4 else 0;
    style.grab_rounding = if (border == .rounded) 4 else 0;
    style.scrollbar_rounding = rounding;
    panel_rounding = rounding;
    item_rounding = style.frame_rounding;
    style.window_padding = .{ space_md, space_md };
    style.frame_padding = .{ space_sm, space_xs };
    style.item_spacing = .{ space_sm, space_sm };
    style.item_inner_spacing = .{ space_xs, space_xs };
    style.cell_padding = .{ space_sm, space_sm };
    style.indent_spacing = space_md;
    style.scrollbar_size = 12;
}
