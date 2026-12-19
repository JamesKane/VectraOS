#!/usr/bin/env bash
# Warm boot over the cpu link: the guest's first boot is told, through the launcher's ctl, to replace its kernel and bootfs with the boot image's own,
# under a command line of its own. The same QEMU must say `warm boot 1` and the new command line, bring its cores up again and its services (the
# launcher answers twice in one log: patterns starting 2x: must appear twice). The command ends the guest's session, so the link's exit is not judged.
# Written for this tree. Correctness only.
#   check-warm.sh ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
export ATHANOR_INPUT_TWICE=1 ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_ENDS=1
ATHANOR_LINK_CMD="warmboot 'athanor.test=warm' 'athanor.answer=43'" ATHANOR_LINK_EXPECT='' \
  "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" \
  '^athanor: launcher: warm boot$' '^athanor: warm boot 1$' '^athanor: cmdline [0-9]+ bytes: "athanor.test=warm athanor.answer=43"$' \
  '2x:^athanor: 4 cores online' '2x:^athanor: frame table: ' '2x:^athanor: launcher: taisced answers$' '2x:^athanor: launcher: radharc answers$' || exit 1
echo "ok: a warm boot replaced the kernel and bootfs and the system came up again"
