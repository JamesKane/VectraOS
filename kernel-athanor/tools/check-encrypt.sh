#!/usr/bin/env bash
# fs(4)'s `--encrypt` on a blank disk, and its prompt at the keyboard: the passphrase, typed twice, makes the volume, once the two are the same, and what waits for /data goes on; fs is
# killed, so the volume is locked again; a wrong passphrase is asked for again, and the right one opens it, with the file written before. vx fsck then
# opens the disk with the same passphrase, and with no other. On the desktop's services (DESK-ESP-DIR) Radharc asks the
# same of the screen. Correctness only.
#   check-encrypt.sh ESP-DIR EDK2-DIR CORES PLAIN-ESP-DIR DESK-ESP-DIR
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
vx="${ATHANOR_VX:?}"
export ATHANOR_DISK="$work/disk.img" ATHANOR_LINK_ROOT="$here/../tests/link-fixture"
"$vx" disk "$ATHANOR_DISK" 64M 'taisce:*' --blank >"$work/make.log" 2>&1 || { cat "$work/make.log"; echo "FAIL: vx disk"; exit 1; }
asked='^fs: /dev/sdF1/taisce: encrypted; its passphrase is asked for on the console$'
export ATHANOR_KEEP_LOG="$work/console.log"
ATHANOR_TYPE="$asked=>o p e n spc s e s a m e ret o p e n spc s e s a m r ret
^fs: /dev/sdF1/taisce: two passphrases typed for a new volume that differ\$=>o p e n spc s e s a m e ret o p e n spc s e s a m e ret
2x:$asked=>w r o n g ret
^fs: /dev/sdF1/taisce: a passphrase no slot takes\$=>o p e n spc s e s a m e ret"
export ATHANOR_TYPE
ATHANOR_LINK_CMD='cat /svc/fs/status; echo kept >/data/kept; echo sync >/svc/fs/ctl; while(! ~ `{cat /svc/fs/status} *'"'sync done'"'*) sleep 1; echo kill fs >/svc/launcher/ctl; while(! ~ `{cat /svc/fs/status} '"'volume locked'"'*) sleep 1; echo locked again; cat /data/kept; echo read again' \
ATHANOR_LINK_EXPECT='volume locked, new' ATHANOR_LINK_ALSO='locked again' ATHANOR_LINK_ALSO2='read again' ATHANOR_KEEP_LINK="$work/link.out" \
  "$here/check-boot-uefi.sh" "$1" "$2" "$3" "2x:$asked" '^fs: /dev/sdF1/taisce: made a volume$' '^fs: /dev/sdF1/taisce: a passphrase no slot takes$' \
  '^fs: /dev/sdF1/taisce: mounted the volume$' '^cpu: session ended' || exit 1
grep -q '^kept$' "$work/link.out" || { echo "FAIL: the file is not there after the second unlock"; cat "$work/link.out"; exit 1; }
echo wrong | "$vx" fsck "$ATHANOR_DISK" >/dev/null 2>&1 && { echo "FAIL: vx fsck opened the volume with a wrong passphrase"; exit 1; }
echo "open sesame" | "$vx" fsck "$ATHANOR_DISK" || { echo "FAIL: vx fsck"; exit 1; }
unsaid() { if grep -aqiE "sesam[er]" "$ATHANOR_KEEP_LOG"; then echo "FAIL: a passphrase is in the log"; exit 1; fi; }
unsaid
"$vx" disk "$ATHANOR_DISK" 64M 'taisce:*' --blank >"$work/make.log" 2>&1 || { echo "FAIL: vx disk, again"; exit 1; }
ATHANOR_TYPE="^radharc: the volume is locked: its passphrase is asked for on the screen\$=>o p e n spc s e s a m e ret
^radharc: the new volume's passphrase is asked for again, to compare\$=>o p e n spc s e s a m r ret
^radharc: the two passphrases typed for the new volume differ\$=>o p e n spc s e s a m e ret
2x:^radharc: the new volume's passphrase is asked for again, to compare\$=>o p e n spc s e s a m e ret" \
ATHANOR_LINK_AFTER='^fs: /dev/sdF1/taisce: made a volume$' ATHANOR_LINK_CMD='echo ours >/data/ours; cat /data/ours' ATHANOR_LINK_EXPECT=ours ATHANOR_LINK_ALSO= ATHANOR_LINK_ALSO2= \
  "$here/check-boot-uefi.sh" "$5" "$2" "$3" '^fs: /dev/sdF1/taisce: made a volume$' '^athanor: launcher: console answers$' '^cpu: session ended$' || exit 1
unsaid
echo "open sesame" | "$vx" fsck "$ATHANOR_DISK" || { echo "FAIL: vx fsck, of the volume made at the screen"; exit 1; }
echo "ok: a new volume encrypted by the passphrase typed twice, at the console and on the screen, locked, and opened by it alone"
