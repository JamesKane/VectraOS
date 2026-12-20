#!/usr/bin/env bash
# The cpu link answers while a read waits: a session starts a read of the terminal's dev/cons, which waits (its input stays open and silent),
# and meanwhile reads a file of the terminal's tree, which must be answered; linkd then reports more than one read in flight, ends the session
# with the waiting read flushed, and a second, interactive session still runs. Nothing here is timed: the file is read after the wait has begun
# because rc's `sleep` lets the link carry the wait first, and what is judged is that the answer came and the reads overlapped.
#   check-router.sh ESP-DIR EDK2-DIR CORES VX ARCH
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"; arch="$5"
export ATHANOR_ARCH="$arch" ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_LINK_HOLDIN=1
export ATHANOR_LINK_CMD='cat /mnt/term/dev/cons & sleep 2; cat /mnt/term/root/hello.txt; echo router-first-done'
export ATHANOR_LINK_EXPECT='router-first-done' ATHANOR_LINK_ALSO='from-the-terminal'
export ATHANOR_LINK_INPUT='echo router-second-ok' ATHANOR_LINK_EXPECT2='router-second-ok'
exec "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^athanor: linkd: peak [2-9] reads in flight$' '^athanor: linkd: session ended$'
