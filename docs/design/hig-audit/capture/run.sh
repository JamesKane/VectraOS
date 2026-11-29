#!/bin/bash
# How the HIG audit's screenshots were taken (2026-11-29). The scripts keep the scratch
# paths they ran with (/tmp/claude-work); change them to taste.
#
# 1. The desktop image needs tier 1 (rio, Deskbar and Tracker are full Swift). The tier 1
#    toolchain's Foundation build failed in this worktree on the Mac (CMake added the Xcode
#    SDK's -isysroot), so the userland came from the main checkout's finished build:
#    mkbootfs-desktop.sh is main's `bootfs-desktop.img` command with its output moved to
#    scratch (it reads main's programs and writes nothing there), and the ESP was this tree's
#    build/arm64/esp-desktop with that bootfs.img over its own (same kernel). No UI source
#    changed between that build and this tree (nothing under ui/, shell/ or services/radharc).
# 2. run.sh boots that ESP under QEMU at 1280x800 on a virtio-gpu, with a QMP socket for the
#    tablet; qemu.sh's --then runs a tour script once the launcher has started.
# 3. lib.sh: screendumps (vx qemu-monitor, then sips to PNG) and keys (sendkey). qmp.sh: an
#    absolute pointer (the monitor's mouse_move is relative and accelerated: it can't aim).
# 4. The first screen has the trusted prompt (chords asks for service=shortcuts); every tour
#    first taps "This session" at (788, 449).
#
# run.sh THEN-SCRIPT [timeout]: boots the desktop ESP at 1280x800 and runs THEN-SCRIPT against the monitor.
B=/Users/jkane/Projects/OS/VectraOS/.claude/worktrees/agent-a55d54e154208eb52/build/arm64
rm -rf /tmp/claude-work/qrun
cd /Users/jkane/Projects/OS/VectraOS/.claude/worktrees/agent-a55d54e154208eb52
tools/qemu.sh --test "launcher: started" --then "$1" --timeout "${2:-240}" --screendump-device gpu0 arm64 /tmp/claude-work/esp /tmp/claude-work/qrun $B/edk2 \
  -qmp unix:/tmp/claude-work/qmp.sock,server=on,wait=off -device virtio-gpu-pci,id=gpu0,iommu_platform=on,disable-legacy=on,max_outputs=2,edid=on,xres=1280,yres=800 > /tmp/claude-work/lastrun.log 2>&1
echo "exit $?"
