#!/bin/bash
# How the HIG audit's screenshots were taken (2026-11-29), and how the 1920x1080 ones were (same day).
#
# 1. The desktop image needs tier 1 (rio, Deskbar and Tracker are full Swift): `cmake --build
#    build/arm64 --target esp-desktop` builds build/arm64/esp-desktop, the ESP that boots it.
#    (The first captures, at 1280x800, ran an ESP assembled from another tree's finished tier 1
#    programs, because the toolchain's Foundation build failed in that worktree on the Mac: CMake
#    added the Xcode SDK's -isysroot. mkbootfs-desktop.sh is that assembly.)
# 2. run.sh boots an ESP under QEMU on a virtio-gpu of RES (default 1280x800; the board's mode
#    is 1920x1080), with a QMP socket for the tablet; qemu.sh's --then runs a tour script once
#    the launcher has started. The monitor's screendump needs no display, so qemu.sh's -display
#    none is fine.
# 3. lib.sh: screendumps (vx qemu-monitor, then sips to PNG) and keys (sendkey). qmp.sh: an
#    absolute pointer (the monitor's mouse_move is relative and accelerated: it can't aim).
#    Both read SCREEN_W and SCREEN_H, which run.sh sets from RES.
# 4. The first screen has the trusted prompt (chords asks for service=shortcuts); every tour
#    first taps its "Allow this session" button (at 1920x1080: 1083, 589).
# 5. tour-1080.sh is the 1920x1080 tour: the VectraOS menu, the Preferences submenu, a running
#    app's menu, Inspector, Guide, Find and Appearance. Its coordinates are that screen's; the
#    other tours' are 1280x800's.
#
# run.sh ESP THEN-SCRIPT [RES] [timeout]
# Set VX to a built vx (default .build/debug/vx), OUT to where the screenshots go.
ESP=$1; THEN=$2; RES=${3:-1280x800}; T=${4:-240}
W=${RES%x*}; H=${RES#*x}
ROOT=$(cd "$(dirname "$0")/../../../.." && pwd)
export SCREEN_W=$W SCREEN_H=$H QMP=/tmp/hig-qmp.sock OUT=${OUT:-/tmp/hig-shots}
export VX=${VX:-$ROOT/.build/debug/vx}
mkdir -p "$OUT"
rm -rf /tmp/hig-qrun
cd "$ROOT"
tools/qemu.sh --test "launcher: started" --then "$THEN" --timeout "$T" arm64 "$ESP" /tmp/hig-qrun "${EDK2:-$ROOT/build/arm64/edk2}" \
  -qmp unix:$QMP,server=on,wait=off \
  -device virtio-gpu-pci,id=gpu0,iommu_platform=on,disable-legacy=on,max_outputs=2,edid=on,xres=$W,yres=$H > /tmp/hig-lastrun.log 2>&1
echo "exit $?"
