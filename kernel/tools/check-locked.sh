#!/usr/bin/env bash
# An encrypted volume (fs(4), `vx disk --encrypt`): while it is locked every service starts, those that mount /data too, whose first use of it waits; a
# wrong passphrase is refused; the right one, written to fs's ctl over the cpu link, serves /data, and what waited goes on: launch-test's whole run, in which fs is killed, so the volume is locked again, and unlocked again.
# Then the volume holds what was written, for vx fsck with the passphrase. Correctness only.
# The desktop's services (PLAIN-ESP-DIR) on another such volume: Radharc asks for the passphrase on a screen that is black but for the question, a wrong one
# typed at the keyboard is refused, and a cpu session unlocks it: the question goes, and the desktop goes on. The console's log is on the screen before it, and none of it on the question's.
#   check-locked.sh ESP-DIR EDK2-DIR CORES PLAIN-ESP-DIR
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
vx="${ATHANOR_VX:?}"; plain="$4"; set -- "$1" "$2" "$3"
export ATHANOR_DISK="$work/disk.img" ATHANOR_KEEP_LOG="$work/console.log" ATHANOR_LINK_ROOT="$here/../tests/link-fixture"
echo "open sesame" | "$vx" disk "$ATHANOR_DISK" 64M 'taisce:*' --encrypt >"$work/make.log" 2>&1 || { cat "$work/make.log"; echo "FAIL: vx disk"; exit 1; }
ATHANOR_LINK_CMD='cat /svc/fs/status; echo unlock sesame >/svc/fs/ctl; if(! ~ $status '"''"') echo wrong one refused; cat /svc/fs/status; echo unlock open sesame >/svc/fs/ctl; if(~ $status '"''"') echo right one taken; echo kept >/data/kept; cat /data/kept; while(! ~ `{cat /svc/fs/status} '"'volume locked'"'*) sleep 1; echo unlock open sesame >/svc/fs/ctl; echo locked again' \
ATHANOR_LINK_EXPECT="wrong one refused" ATHANOR_LINK_ALSO="right one taken" ATHANOR_LINK_ALSO2="locked again" \
  "$here/check-boot-uefi.sh" "$@" '^fs: /dev/sdF1/taisce: encrypted' '^swift: launch passed$' '^athanor: launcher: launch-test ended with 0$' || exit 1
# The launch was over, the cpu link served and launch-test ran before the volume was mounted; launch-test was done only after.
at() { tr -d '\r' <"$ATHANOR_KEEP_LOG" | grep -nE -m1 -- "$1" | cut -d: -f1; }
mounted="$(at '^fs: /dev/sdF1/taisce: mounted the volume$')"
for line in '^athanor: launcher: hardware: ' '^cpu: ready on /dev/serial0$' '^swift: launch started$'; do
  n="$(at "$line")"
  [ "${n:-999999}" -lt "${mounted:-0}" ] || { echo "FAIL: '$line' is at line ${n:-none}, the mount at line ${mounted:-none}: the lock held it up"; exit 1; }
done
[ "$(at '^swift: launch passed$')" -gt "$mounted" ] || { echo "FAIL: launch-test did not wait for the volume"; exit 1; }
[ -n "$(at '^athanor: launcher: boot 1 of the volume')" ] || { echo "FAIL: the boot is not counted on the volume"; exit 1; }
echo "open sesame" | "$vx" fsck "$ATHANOR_DISK" || { echo "FAIL: vx fsck"; exit 1; }

echo "open sesame" | "$vx" disk "$ATHANOR_DISK" 64M 'taisce:*' --encrypt >"$work/make.log" 2>&1 || { echo "FAIL: vx disk, again"; exit 1; }
ATHANOR_TYPE="^radharc: the volume is locked: its passphrase is asked for on the screen\$=>@$work/screen.ppm w r o n g ret" \
ATHANOR_LINK_AFTER="^radharc: that passphrase doesn't open the volume\$" \
ATHANOR_LINK_CMD='cat /svc/fs/status; echo unlock open sesame >/svc/fs/ctl; echo ours >/data/ours; cat /data/ours' ATHANOR_LINK_EXPECT="volume locked" ATHANOR_LINK_ALSO=ours \
  "$here/check-boot-uefi.sh" "$plain" "$2" "$3" '^console: the system log on the screen, ' \
  '^athanor: launcher: windows answers$' '^console: the system log in a window, ' '^cpu: session ended$' || exit 1
# The screen while it asked: black, and the question's panel.
od -An -v -tx1 -j"$(head -3 "$work/screen.ppm" | wc -c | tr -d " ")" "$work/screen.ppm" | tr -d ' \n' | fold -w6 | sort | uniq -c | sort -rn >"$work/colours"
black="$(sed -n 's/^ *\([0-9]*\) 000000$/\1/p' "$work/colours")"; face="$(sed -n 's/^ *\([0-9]*\) c8ccd0$/\1/p' "$work/colours")"
all="$(awk '{ n += $1 } END { print n + 0 }' "$work/colours")"
[ "${face:-0}" -gt 20000 ] && [ "${black:-0}" -gt $((all * 3 / 4)) ] || { echo "FAIL: the screen is not the question alone, on black: $(head -4 "$work/colours")"; exit 1; }
echo "ok: a locked volume held up nothing, and served once unlocked"
