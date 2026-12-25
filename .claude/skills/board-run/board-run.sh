#!/bin/bash
# board-run.sh IMAGE_DIR LOG [BACKUP_NAME]
# board-run.sh --judge LOG      judge a console log again; no board
#
# One VectraOS boot of the Orange Pi 6 Plus from its FreeBSD
# (docs/boards/orangepi-6-plus/README.md, "Booting VectraOS on it"):
#  0. takes a copy of IMAGE_DIR's files and checks that they can't write the
#     board's NVMe disks (check-disk-writes.sh); the copy is what is deployed;
#  1. takes the board's lock, /root/vx-board.lock;
#  2. captures COM2 into LOG from before the boot;
#  3. copies the image's croi/ and loader onto the ESP (BOARD_ESP, by GPT id:
#     the NVMe disks have swapped names, nda0 and nda1), keeping
#     the previous croi/ as BACKUP_NAME if given and not already there;
#  4. sets the VectraOS entry (BOOT_ENTRY, default 000A) as BootNext and
#     reboots;
#  5. waits for the image's last line (BOARD_DEADLINE, 6 minutes), then
#     for FreeBSD to answer again (BOARD_RETURN, 10 minutes from the
#     run's end: it can take minutes), and releases the lock.
#
# A board that doesn't answer at the start may be in another run's
# VectraOS boot or rebooting to FreeBSD: the run waits for it
# (BOARD_WAIT, 15 minutes), and for another live run of this host (a
# lock directory in TMPDIR), before it says locked or no-board.
# The last line is always `BOARDRUN DONE <status>`: passed, failed,
# timeout, reset-hang (nothing on the console 100 s after the reset: the
# board needs a power cycle), refused (the disk check), no-console (no
# serial cable), locked, no-board, copy-failed or deploy-failed.
#
# The lock holds "host pid epoch tag". A lock is stale, and is broken,
# when its owner is a dead process on this host or it is older than
# BOARD_STALE_MIN minutes (default 20; a run takes 11 at most). Any other
# held lock refuses the run.
#
# A failure anywhere in the log fails the run, whatever its last line: the
# launcher reboots after a test that failed as after one that passed. The
# serial console drops lines, so a missing line proves nothing.
#
# Settings (environment):
#   BOARD        root@opi6plus (the name follows FreeBSD's DHCP lease: it
#                has been .19, .32 and .16)
#   BOARD_ALIAS  192.168.0.19 (the board's FreeBSD has .19's host key;
#                a different install once answered at .32 with other
#                keys, so never connect to .32 without the alias)
#   BOARD_TTY    /dev/cu.usbserial-ABSCDIMD (COM2, the board's cuau2)
#   BOARD_PASS   the image's last line, a regular expression (default: the
#                reboot image's, `athanor: launcher: rebooting`)
#   BOARD_FAIL   what fails a run, in place of the default
#   BOARD_MAY_WRITE  check-disk-writes.sh's, on the owner's yes only
#   BOARD_TAG    who is running, e.g. a branch or session (default: user)
set -u
# The run's last line, and what fails it: a check, a panic, a lockup, or a
# loader or a driver that isn't what the board needs.
pass_re=${BOARD_PASS:-athanor: launcher: rebooting}
fail_re=${BOARD_FAIL:-(test|probe|conformance|smpstress): FAILED|checks passed, [1-9][0-9]* FAILED|PANIC|lockup:|croi loader: unsupported}

# judge LOG: passed, failed, or nothing yet. Failures are looked for first.
judge() {
  if LC_ALL=C grep -aEq "$fail_re" "$1"; then echo failed
  elif LC_ALL=C grep -aEq "$pass_re" "$1"; then echo passed; fi
}
# What a report quotes.
summary() {
  LC_ALL=C grep -aE "of [0-9]+ checks|$fail_re" "$1" | tr -d '\r' | cut -c1-200 | awk '!seen[$0]++'
}
if [[ ${1:-} == --judge ]]; then
  [[ -f ${2:-} ]] || { echo "usage: board-run.sh --judge LOG"; exit 2; }
  summary "$2"
  verdict=$(judge "$2")
  echo "${verdict:-no last line}"
  [[ $verdict == passed ]]
  exit
fi
image=${1:?usage: board-run.sh IMAGE_DIR LOG [BACKUP_NAME]}
log=${2:?usage: board-run.sh IMAGE_DIR LOG [BACKUP_NAME]}
backup=${3:-}
here=$(cd "$(dirname "$0")" && pwd)
board=${BOARD:-root@opi6plus}
alias_=${BOARD_ALIAS:-192.168.0.19}
tty=${BOARD_TTY:-/dev/cu.usbserial-ABSCDIMD}
entry=${BOOT_ENTRY:-000A}
# The partition Boot000A names (efibootmgr -v), by its GPT id.
esp=${BOARD_ESP:-/dev/gptid/bbec220e-a11b-4b8d-82b0-6aadb2cfbe9f}
stale_min=${BOARD_STALE_MIN:-20}
wait_s=${BOARD_WAIT:-900}
return_s=${BOARD_RETURN:-600}
local_lock=${TMPDIR:-/tmp}/vx-board-run.lock
ssh_=(ssh -o HostKeyAlias="$alias_" -o BatchMode=yes -o ConnectTimeout=8)
scp_=(scp -q -o HostKeyAlias="$alias_" -o BatchMode=yes -o ConnectTimeout=8)
owner="$(hostname -s) $$ $(date +%s) ${BOARD_TAG:-$USER}"
status=unknown
locked=no

finish() {
  [[ ${have_local:-no} == yes ]] && rm -rf "$local_lock"
  [[ -n ${cat_pid:-} ]] && { kill "$cat_pid"; wait "$cat_pid"; } 2>/dev/null
  [[ -n ${copy:-} ]] && rm -rf "$copy"
  [[ $locked == yes ]] && "${ssh_[@]}" "$board" 'rm -f /root/vx-board.lock' 2>/dev/null
  echo "BOARDRUN DONE $status"
}
trap finish EXIT

# The image as it is now: a run can wait for the board while a build
# replaces the files, and what is checked must be what is deployed.
copy=$(mktemp -d "${TMPDIR:-/tmp}/vx-board-image.XXXXXX") || { status=copy-failed; exit 1; }
mkdir -p "$copy/croi" "$copy/EFI/BOOT"
cp "$image/croi/kernel.elf" "$image/croi/bootfs.img" "$image/croi/cmdline" "$copy/croi/" &&
  cp "$image/EFI/BOOT/BOOTAA64.EFI" "$copy/EFI/BOOT/" || { status=copy-failed; exit 1; }
"$here/check-disk-writes.sh" "$copy" || { status=refused; exit 1; }

# This host's runs one at a time: a run in its VectraOS boot holds the
# board though FreeBSD can't show its lock then. mkdir is atomic.
start=$SECONDS
until mkdir "$local_lock" 2>/dev/null; do
  other=$(cat "$local_lock/pid" 2>/dev/null)
  if [[ $other =~ ^[0-9]+$ ]] && ! kill -0 "$other" 2>/dev/null; then
    rm -rf "$local_lock"
    continue
  fi
  if ((SECONDS - start > wait_s)); then
    echo "board-run: another run here holds the board: ${other:-?}"
    status=locked
    exit 1
  fi
  sleep 15
done
echo $$ > "$local_lock/pid"
have_local=yes
# The board, which may still be rebooting from the last run.
until "${ssh_[@]}" "$board" true 2>/dev/null; do
  if ((SECONDS - start > wait_s)); then
    echo "board-run: the board does not answer at $board"
    status=no-board
    exit 1
  fi
  sleep 15
done

# The lock. noclobber makes taking it atomic.
take() { "${ssh_[@]}" "$board" "sh -c 'set -C; echo \"$owner\" > /root/vx-board.lock'" 2>/dev/null; }
if ! take; then
  held=$("${ssh_[@]}" "$board" 'cat /root/vx-board.lock 2>/dev/null')
  if [[ -z $held ]] && ! "${ssh_[@]}" "$board" true 2>/dev/null; then
    echo "board-run: the board does not answer at $board"
    status=no-board
    exit 1
  fi
  read -r h pid t _ <<<"$held"
  dead=no
  [[ $h == "$(hostname -s)" && $pid =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null && dead=yes
  old=no
  [[ $t =~ ^[0-9]+$ ]] && (($(date +%s) - t > stale_min * 60)) && old=yes
  # A lock in the old format ("session ID DATE") has no epoch; treat it as old.
  [[ ! $t =~ ^[0-9]+$ ]] && old=yes
  if [[ $dead == yes || $old == yes ]]; then
    echo "board-run: breaking a stale lock: $held"
    "${ssh_[@]}" "$board" 'rm -f /root/vx-board.lock'
    take || { echo "board-run: lost the lock to another run"; status=locked; exit 1; }
  else
    echo "board-run: the board is held: $held"
    status=locked
    exit 1
  fi
fi
locked=yes

[[ -e $tty ]] || { echo "board-run: no serial console at $tty: is the cable plugged in?"; status=no-console; exit 1; }
# The console, from before the boot, held open at 115200: macOS forgets
# `stty -f`'s settings when the descriptor closes, and `cat` then records
# nothing.
: > "$log"
: > "$log.times"
# To the deadline and past the reset after it (9 minutes, as the usual 6 have).
BOARD_TTY=$tty python3 "$here/listen.py" "$log" $((${BOARD_DEADLINE:-360} + 540)) &
cat_pid=$!

# The image onto the ESP.
"${scp_[@]}" "$copy/croi/kernel.elf" "$copy/croi/bootfs.img" "$copy/croi/cmdline" \
  "$copy/EFI/BOOT/BOOTAA64.EFI" "$board:/tmp/" || { status=copy-failed; exit 1; }
"${ssh_[@]}" "$board" "set -e
  mkdir -p /tmp/esp
  mount -t msdosfs $esp /tmp/esp
  if [ -n '$backup' ] && [ ! -e /tmp/esp/$backup ]; then cp -R /tmp/esp/croi /tmp/esp/$backup; fi
  cp /tmp/kernel.elf /tmp/bootfs.img /tmp/cmdline /tmp/esp/croi/
  cp /tmp/BOOTAA64.EFI /tmp/esp/EFI/vectra/BOOTAA64.EFI
  sync
  ls -la /tmp/esp/croi /tmp/esp/EFI/vectra
  umount /tmp/esp
  efibootmgr -n -b $entry >/dev/null
  efibootmgr | grep -i bootnext
  echo deployed" || { status=deploy-failed; exit 1; }
"${ssh_[@]}" "$board" 'shutdown -r now' >/dev/null 2>&1

# The last line, a failure, or the deadline. The firmware's first line comes
# within seconds of a reset: a console still empty after 100 s is a board
# that hung in it, before any of our code.
deadline=$((SECONDS + ${BOARD_DEADLINE:-360}))
silent=$((SECONDS + 100))
while ((SECONDS < deadline)); do
  sleep 5
  verdict=$(judge "$log")
  if [[ -n $verdict ]]; then
    # What else came with that line.
    sleep 2
    status=$(judge "$log")
    break
  fi
  if ((SECONDS >= silent)) && [[ ! -s $log ]]; then
    echo "board-run: no byte on the console since the reset: the board hung before its firmware (power cycle), or the cable is on another port"
    status=reset-hang
    exit 1
  fi
done
[[ $status == unknown ]] && status=timeout
# FreeBSD back, so the lock can be released.
back=$((SECONDS + return_s))
while ((SECONDS < back)); do
  "${ssh_[@]}" "$board" true 2>/dev/null && break
  sleep 10
done
((SECONDS < back)) || echo "board-run: FreeBSD hasn't answered in $return_s s; the next run waits for it"
summary "$log"
