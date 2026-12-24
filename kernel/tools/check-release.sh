#!/usr/bin/env bash
# The release build (D209): the kernel built without the self-tests and the harness (-DATHANOR_RELEASE) still boots the system to the
# point its services answer. (That it holds none of their code is checked at its link, cmake/CheckNoSelfTests.cmake.) Correctness only.
#   check-release.sh ESP-DIR EDK2-DIR CORES
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$esp" "$work/esp"
# The command line asks for more than a release has: its programs start at INFO all the same.
printf '%s croi.log=trace,levels-warn=warning' "$(cat "$esp/croi/cmdline")" >"$work/esp/croi/cmdline"
"$here/check-boot-uefi.sh" "$work/esp" "$edk2" "$cores" '^athanor: [0-9]+ cores online$' '^athanor: launcher: fs answers$' '^athanor: launcher: windows answers$' \
  '^W> levels: passed at info$' '^W> levels-warn: passed at warning$' || exit 1
echo "ok: the release kernel boots the system, and starts its programs at INFO"
