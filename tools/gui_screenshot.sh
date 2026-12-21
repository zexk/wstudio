#!/usr/bin/env bash
# GUI screenshot verification pipeline.
#
# Renders wstudio's GUI frontend on a private Xvfb display so it can be
# screenshotted and driven with xdotool without ever touching the user's
# real X session (:0) or leaving stray windows on their desktop - the GUI
# equivalent of docs/tui-screenshots.md's private tmux socket idiom.
#
# Usage:
#   tools/gui_screenshot.sh capture [project.wsj] OUTPUT.png
#       One-shot: start, wait for the window, screenshot, stop. Use this
#       for "does it render" checks.
#
#   tools/gui_screenshot.sh start [project.wsj]
#   tools/gui_screenshot.sh run -- <command...>     # e.g. run -- xdotool key Tab
#   tools/gui_screenshot.sh shot OUTPUT.png
#   tools/gui_screenshot.sh stop
#       Granular form for interactive passes: start once, then any number
#       of run/shot round-trips (click, drag, verify), then stop.
#
# Sessions: every session has a name and its own state, home and logs, so
# two agents driving screenshots at once never stop each other's app. Set
# WSTUDIO_GUI_SHOT=<name> to pick one; `start` without it makes up a name
# and prints the export line. The other commands may leave it unset only
# while exactly one session is running.
#
# Rebuild first: `zig build test` does not reliably refresh
# zig-out/bin/wstudio (separate build targets) - run plain `zig build`
# before a screenshot pass, per docs/tui-screenshots.md.
#
# xdotool and imagemagick aren't in the project devShell (X11 is only
# there for linking); they're fetched ad hoc via `nix shell`, same spirit
# as tools/ansi2png.py's ad hoc Pillow env. Xvfb itself is expected to
# already be on PATH.

set -euo pipefail

GEOMETRY="${WSTUDIO_GUI_SHOT_GEOMETRY:-1440x900x24}"
SESSIONS="${TMPDIR:-/tmp}/wstudio-gui-shot-$(id -u)"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$REPO_ROOT/zig-out/bin/wstudio"
TEMPLATE_INIT="${TEMPLATE_INIT:-$REPO_ROOT/examples/init.lua}"

nx() {
  nix shell nixpkgs#xdotool nixpkgs#imagemagick --command "$@"
}

pick_display() {
  local n=90
  while [ -e "/tmp/.X11-unix/X$n" ] || [ -e "/tmp/.X$n-lock" ]; do
    n=$((n + 1))
  done
  echo "$n"
}

# Sessions whose Xvfb is gone (killed, rebooted) are dropped as found, so a
# crash never leaves one that blocks the single-session shorthand forever.
live_sessions() {
  [ -d "$SESSIONS" ] || return 0
  local dir
  for dir in "$SESSIONS"/*/; do
    [ -f "$dir/state.env" ] || continue
    local XVFB_PID=""
    # shellcheck disable=SC1091
    source "$dir/state.env"
    if kill -0 "$XVFB_PID" 2>/dev/null; then
      basename "$dir"
    else
      rm -rf "$dir"
    fi
  done
}

# Sets SESSION_DIR for run/shot/stop: the named session, or the only one.
select_session() {
  local name="${WSTUDIO_GUI_SHOT:-}"
  if [ -z "$name" ]; then
    local -a live
    mapfile -t live < <(live_sessions)
    if [ "${#live[@]}" -eq 0 ]; then
      echo "gui_screenshot: no session running - run 'start' first" >&2
      exit 1
    elif [ "${#live[@]}" -gt 1 ]; then
      echo "gui_screenshot: ${#live[@]} sessions running (${live[*]}) - set WSTUDIO_GUI_SHOT to the one you started" >&2
      exit 1
    fi
    name="${live[0]}"
  fi
  SESSION_DIR="$SESSIONS/$name"
  if [ ! -f "$SESSION_DIR/state.env" ]; then
    echo "gui_screenshot: no session named '$name' - run 'start' first" >&2
    exit 1
  fi
  # shellcheck disable=SC1091
  source "$SESSION_DIR/state.env"
}

cmd_start() {
  local project="${1:-}"
  local name="${WSTUDIO_GUI_SHOT:-}"

  if [ ! -x "$BIN" ]; then
    echo "gui_screenshot: $BIN not found - run 'zig build' first" >&2
    exit 1
  fi
  mkdir -p "$SESSIONS"
  if [ -z "$name" ]; then
    SESSION_DIR="$(mktemp -d "$SESSIONS/XXXXXX")"
    name="$(basename "$SESSION_DIR")"
  else
    SESSION_DIR="$SESSIONS/$name"
    if live_sessions | grep -qx "$name"; then
      echo "gui_screenshot: session '$name' is already running - stop it first" >&2
      exit 1
    fi
    rm -rf "$SESSION_DIR"
    mkdir -p "$SESSION_DIR"
  fi
  local clean_home="$SESSION_DIR/home"

  local display
  display="$(pick_display)"

  Xvfb ":$display" -screen 0 "$GEOMETRY" >"$SESSION_DIR/xvfb.log" 2>&1 &
  local xvfb_pid=$!

  for _ in $(seq 1 50); do
    [ -e "/tmp/.X11-unix/X$display" ] && break
    sleep 0.1
  done
  if [ ! -e "/tmp/.X11-unix/X$display" ]; then
    kill "$xvfb_pid" 2>/dev/null || true
    echo "gui_screenshot: Xvfb never came up, see $SESSION_DIR/xvfb.log" >&2
    exit 1
  fi

  # Force the X11 backend: GLFW prefers Wayland if WAYLAND_DISPLAY leaks
  # in from the real session, and Xvfb only speaks X11.
  #
  # Always load the template config (-u), never the user's real
  # ~/.config/wstudio/init.lua - a user-tuned gui_font_size (or window
  # size, theme, ...) skews every layout measurement a screenshot pass
  # would otherwise catch as a real bug.
  mkdir -p "$clean_home/.config" "$clean_home/.local/state"

  local -a args=(-u "$TEMPLATE_INIT" --gui)
  if [ -n "$project" ]; then
    local clean_project
    clean_project="$clean_home/$(basename "$project")"
    cp "$project" "$clean_project"
    args+=("$clean_project")
  fi
  (
    unset WAYLAND_DISPLAY
    export DISPLAY=":$display"
    export HOME="$clean_home"
    export XDG_CONFIG_HOME="$clean_home/.config"
    export XDG_STATE_HOME="$clean_home/.local/state"
    exec "$BIN" "${args[@]}"
  ) >"$SESSION_DIR/app.log" 2>&1 &
  local app_pid=$!

  # The window is titled "<project> - wstudio", so match the suffix rather
  # than a fixed name (it used to be the literal "wstudio GUI prototype").
  if ! DISPLAY=":$display" nx timeout 10 xdotool search --sync --name "wstudio" >/dev/null; then
    kill "$app_pid" "$xvfb_pid" 2>/dev/null || true
    echo "gui_screenshot: window never appeared, see $SESSION_DIR/app.log" >&2
    exit 1
  fi

  {
    echo "DISPLAY=:$display"
    echo "XVFB_PID=$xvfb_pid"
    echo "APP_PID=$app_pid"
  } >"$SESSION_DIR/state.env"

  echo "started session $name on DISPLAY :$display (xvfb pid $xvfb_pid, wstudio pid $app_pid)"
  echo "export WSTUDIO_GUI_SHOT=$name"
}

cmd_run() {
  select_session
  DISPLAY="$DISPLAY" nx "$@"
}

cmd_shot() {
  local out="${1:?usage: gui_screenshot.sh shot OUTPUT.png}"
  select_session
  # Window creation precedes first buffer swap, so an immediate capture can
  # catch Xvfb's black root before wstudio draws its first frame.
  sleep 1
  DISPLAY="$DISPLAY" nx import -window root "$out"
  echo "wrote $out"
}

cmd_stop() {
  select_session
  kill "$APP_PID" 2>/dev/null || true
  kill "$XVFB_PID" 2>/dev/null || true
  wait "$APP_PID" 2>/dev/null || true
  wait "$XVFB_PID" 2>/dev/null || true
  rm -rf "$SESSION_DIR"
  echo "stopped"
}

cmd_capture() {
  local project="" out
  if [ "$#" -eq 2 ]; then
    project="$1"
    out="$2"
  else
    out="${1:?usage: gui_screenshot.sh capture [project.wsj] OUTPUT.png}"
  fi
  # Its own session, named here, so a capture never picks up or stops one
  # someone else has open.
  WSTUDIO_GUI_SHOT="capture-$$"
  cmd_start "$project" >/dev/null
  cmd_shot "$out"
  cmd_stop >/dev/null
}

case "${1:-}" in
  start) shift; cmd_start "$@" ;;
  run) shift; [ "${1:-}" = "--" ] && shift; cmd_run "$@" ;;
  shot) shift; cmd_shot "$@" ;;
  stop) cmd_stop ;;
  capture) shift; cmd_capture "$@" ;;
  *)
    echo "usage: $0 {capture [project.wsj] OUTPUT.png | start [project.wsj] | run -- <cmd...> | shot OUTPUT.png | stop}" >&2
    exit 1
    ;;
esac
