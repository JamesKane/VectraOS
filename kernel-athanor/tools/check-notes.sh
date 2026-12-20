#!/usr/bin/env bash
# ^C over the cpu link: an interactive session runs `echo started; sleep 100000; echo not-reached`; once `started` is on the terminal the host sends
# SIGINT to `vx cpu` (the note `interrupt` on dev/cpunote), which ends the sleep and abandons the line, and the same session then runs `echo after-int`:
# it must answer, the line's last command must never run, and the session ends cleanly when its input ends. Nothing here is timed.
#   check-notes.sh ESP-DIR EDK2-DIR CORES VX ARCH
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"; arch="$5"
export ATHANOR_ARCH="$arch" ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$here/../tests/link-fixture"
export ATHANOR_LINK_CMD='echo notes-first-done' ATHANOR_LINK_EXPECT='notes-first-done'
export ATHANOR_LINK_INPUT='echo started; sleep 100000; echo not-reached' ATHANOR_LINK_SIGINT_ON='started'
export ATHANOR_LINK_INPUT2='echo after-int' ATHANOR_LINK_EXPECT2='after-int' ATHANOR_LINK_NOT='not-reached'
exec "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^athanor: linkd: ready$' '^athanor: linkd: session ended$' '^athanor: rc: sigint ended domain [0-9]+$'
