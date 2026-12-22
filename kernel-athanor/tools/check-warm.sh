#!/usr/bin/env bash
# Warm boot over the cpu link, in two phases (the PHASE argument; each is its own ctest, two boots). `own`: the guest's boot is told, through the
# launcher's ctl, to replace its kernel and bootfs with the boot image's own, under a command line of its own. `link`: a boot is told to take a kernel
# and a bootfs from the cpu terminal's files (`warmboot KERNEL BOOTFS option ...`, the images crossing the link). Either way the same QEMU must say `warm boot 1` and the new command line, bring its cores up again and
# its services (the launcher answers twice in one log: patterns starting 2x: must appear twice). The command ends the guest's session, so the link's
# exit is not judged. Written for this tree. Correctness only.
#   check-warm.sh ESP-DIR EDK2-DIR CORES VX KERNEL-ELF BOOTFS-IMAGE own|link
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"; kernel="$5"; bootfs="$6"; phase="${7:?phase: own or link}"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export ATHANOR_INPUT_TWICE=1 ATHANOR_VX="$vx" ATHANOR_LINK_ENDS=1 ATHANOR_BOOT_SECONDS="${ATHANOR_BOOT_SECONDS:-240}"          # two boots, which a loaded machine slows; under a 300 s ctest timeout
common=('^athanor: launcher: warm boot$' '^athanor: warm boot 1$' '^athanor: cmdline [0-9]+ bytes: "athanor.test=warm athanor.answer=43"$'
        '2x:^athanor: 4 cores online' '2x:^athanor: frame table: ' '2x:^athanor: contiguous pool: [1-9][0-9]+ frames at ' '2x:^athanor: launcher: taisced answers$' '2x:^athanor: launcher: radharc answers$')
# amd64: core 0 may take the warm boot inside a trap, its vector still in service; the new kernel ends it as it starts the LAPIC, and its timer ticks.
[ "${ATHANOR_ARCH:-arm64}" != amd64 ] || common+=('2x:^athanor: lapic: 1 interrupt held in service, 1 ended at start, 0 after$' '2x:^athanor: threads: 8 of 8 checks passed, preempted yes')
case "$phase" in
  own)
    ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_CMD="warmboot - - 'athanor.test=warm' 'athanor.answer=43'" ATHANOR_LINK_EXPECT='' \
      "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "${common[@]}" || exit 1
    echo "ok: a warm boot replaced the kernel and bootfs with the boot image's own, and the system came up again" ;;
  link)
    mkdir "$work/root"; cp "$kernel" "$work/root/kernel.elf"; cp "$bootfs" "$work/root/bootfs.img"
    ATHANOR_LINK_ROOT="$work/root" ATHANOR_LINK_CMD="warmboot /mnt/term/root/kernel.elf /mnt/term/root/bootfs.img 'athanor.test=warm' 'athanor.answer=43'" ATHANOR_LINK_EXPECT='' \
      "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "${common[@]}" || exit 1
    echo "ok: a warm boot took a kernel and a bootfs from the terminal's files, and the system came up again" ;;
  *) echo "check-warm.sh: phase must be own or link"; exit 2 ;;
esac
