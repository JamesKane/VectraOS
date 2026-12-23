#!/usr/bin/env bash
# The release build (D209): the kernel built without the self-tests and the harness (-DATHANOR_RELEASE) holds none of their code, and still boots the
# system to the point its services answer. Written for this tree. Correctness only.
#   check-release.sh ESP-DIR EDK2-DIR CORES KERNEL-ELF LLVM-NM
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; kernel="$4"; nm="$5"
left="$("$nm" "$kernel" 2>/dev/null | grep -E 'abiSelfTest|vmSelfTest|threadSelfTest|multiCoreTest|memorySelfTest|runBenchmarks|panicTest|frameTableExercise|callStatusReport' | head -5)"
[ -z "$left" ] || { echo "FAIL: the release kernel still holds test code:"; echo "$left"; exit 1; }
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$esp" "$work/esp"
# The command line asks for more than a release has: its programs start at INFO all the same.
printf '%s croi.log=trace,levels-warn=warning' "$(cat "$esp/croi/cmdline")" >"$work/esp/croi/cmdline"
"$here/check-boot-uefi.sh" "$work/esp" "$edk2" "$cores" '^athanor: [0-9]+ cores online$' '^athanor: launcher: fs answers$' '^athanor: launcher: windows answers$' \
  '^W> levels: passed at info$' '^W> levels-warn: passed at warning$' || exit 1
echo "ok: the release kernel holds no self-test code, boots the system, and starts its programs at INFO"
