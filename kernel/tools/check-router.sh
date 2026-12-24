#!/usr/bin/env bash
# The cpu link answers while a read waits: a session starts a read of the terminal's dev/cpunote in the background, which waits (no note comes),
# and a program that reads rc's terminal, dev/cons, in the foreground, whose input stays open and silent. Once the cpu server says the dev/cpunote read is at the terminal, the host
# gives the input a line and ends it, so the foreground read ends, and the session then reads a file of the terminal's tree, which must be
# answered while the other read still waits; the cpu server then reports more than one read in flight, ends the session with the waiting read flushed,
# and a second, interactive session still runs. Nothing here is timed: each step waits for the one before it.
#   check-router.sh ESP-DIR EDK2-DIR CORES VX ARCH
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"; arch="$5"
export ATHANOR_ARCH="$arch" ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_HOLDIN=1
export ATHANOR_LINK_CMD='cat /mnt/term/dev/cpunote & cat; cat /mnt/term/root/hello.txt; echo router-first-done'
export ATHANOR_LINK_RELEASE_ON='^cpu: a read of dev/cpunote waits$' ATHANOR_LINK_RELEASE_LINE='router-released'
export ATHANOR_LINK_EXPECT='router-first-done' ATHANOR_LINK_ALSO='from-the-terminal' ATHANOR_LINK_ALSO2='router-released'
export ATHANOR_LINK_INPUT='echo router-second-ok' ATHANOR_LINK_EXPECT2='router-second-ok'
exec "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^cpu: at most [2-9] reads at once$' '^cpu: session ended'
