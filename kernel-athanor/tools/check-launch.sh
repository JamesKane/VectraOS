#!/usr/bin/env bash
# Apps on the volume (system/launch/tests/native/Apps.swift), in two boots of one disk: one is put there, installed and started, and what may not run is
# refused; then the launcher finds it installed, and starts it from the volume with other arguments. Correctness only.
#   check-launch.sh ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export ATHANOR_DISK="$work/disk.img"
truncate -s 64M "$ATHANOR_DISK"
end='^athanor: userboot: its domain ended \(reaped\), exit code 0, 0 threads left, 0 frames leaked$'
"$here/check-boot-uefi.sh" "$1" "$2" "$3" '^fs: /dev/sdF1/data: made a volume$' '^swift: launch passed$' \
  '^athanor: launcher: vstamp was built for another system or an older one: build it again and install it again$' \
  '^athanor: launcher: vnone was built for another system or an older one: build it again and install it again$' '^athanor: launcher: launch-test ended with 0$' "$end" || exit 1
"$here/check-boot-uefi.sh" "$1" "$2" "$3" '^fs: /dev/sdF1/data: mounted the volume$' '^athanor: launcher: va installed from the volume$' \
  "^athanor: launcher: vbad not installed: .*'resource' isn't allowed in an app on the volume$" "^athanor: launcher: vtext not installed: .* isn't marked Executable$" \
  '^swift: launch kept passed$' '^athanor: launcher: launch-test ended with 0$' "$end" || exit 1
echo "ok: an app of the volume installed, started, and found again after a reboot"
