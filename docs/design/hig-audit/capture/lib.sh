#!/bin/bash
# Helpers for driving the desktop through QEMU's monitor (sourced by capture scripts).
VX=/Users/jkane/Projects/OS/VectraOS/.claude/worktrees/agent-a55d54e154208eb52/.build/debug/vx
m() { "$VX" qemu-monitor "$QEMU_MONITOR" "$@" >/dev/null; }
OUT=${OUT:-/tmp/claude-work}
shot() { m screendump "$OUT/$1.ppm" ${GPU:-gpu0}; sips -s format png "$OUT/$1.ppm" --out "$OUT/$1.png" >/dev/null; }
# key by QEMU name
k() { m sendkey "$1"; sleep 0.15; }
# type a string
typ() {
  local s="$1" i c
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      [a-z0-9]) k "$c" ;;
      [A-Z]) k "shift-$(echo "$c" | tr A-Z a-z)" ;;
      ' ') k spc ;;
      '/') k slash ;;
      '.') k dot ;;
      '-') k minus ;;
      '>') k shift-dot ;;
      '<') k shift-comma ;;
      ',') k comma ;;
      '=') k equal ;;
      '_') k shift-minus ;;
      '%') k shift-5 ;;
      "'") k apostrophe ;;
      ';') k semicolon ;;
      '*') k shift-8 ;;
      '|') k shift-backslash ;;
      *) echo "typ: no key for $c" >&2 ;;
    esac
  done
}
# pointer: park at the top left, then move relative; absolute x y
home() { for i in 1 2 3 4 5 6 7 8; do m mouse_move -200 -200; done; }
at() { home; local x=$1 y=$2; while ((x > 0)); do d=$((x > 100 ? 100 : x)); m mouse_move $d 0; x=$((x - d)); done; while ((y > 0)); do d=$((y > 100 ? 100 : y)); m mouse_move 0 $d; y=$((y - d)); done; sleep 0.3; }
click() { m mouse_button 1; sleep 0.25; m mouse_button 0; sleep 0.6; }
