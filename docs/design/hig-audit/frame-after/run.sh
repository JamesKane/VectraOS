#!/bin/bash
W=/private/tmp/claude-501/-Users-jkane-Projects-OS-VectraOS/e07ad0bf-6539-44b6-861f-84da40bc2413/scratchpad/work
R=/Users/jkane/Projects/OS/VectraOS/.claude/worktrees/agent-a5dcfeff49b68c64c
rm -rf /private/tmp/claude-501/qw/qrun
cd $R
tools/qemu.sh --test "launcher: started" --then "$1" --timeout "${2:-240}" arm64 $R/build/arm64/esp-desktop /private/tmp/claude-501/qw/qrun /Users/jkane/.local/share/vectraos-edk2 -qmp unix:/private/tmp/claude-501/qw/qmp.sock,server=on,wait=off -device virtio-gpu-pci,id=gpu0,iommu_platform=on,disable-legacy=on,max_outputs=2,edid=on,xres=1280,yres=800 > $W/lastrun.log 2>&1
echo "exit $?"
