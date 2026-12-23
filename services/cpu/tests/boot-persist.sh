#!/usr/bin/env bash
# boot-persist (D105): the cpu image booted twice on one virtio disk,
# cold, as a node is between power cuts. The first boot writes a file to
# /data, the disk's Taisce volume, waits for the group to commit, and
# powers off; the second reads it back. The first boot also installs an app
# on the volume (a copy of bootfs's launch-app, its manifest, marked
# Executable: launcher(8)) and starts it with an argument; the second finds
# it installed by the launcher itself, and starts it with another. The app
# writes the boot's id each time, which has to be another's in the second:
# a setting in use is marked with it (settings(2)). Then vx fsck checks the
# volume.
#
#   boot-persist.sh VX QEMU PORT ARCH ESP WORK EDK2

set -euo pipefail
vx=$1 qemu=$2 port=$3 arch=$4 esp=$5 work=$6 edk2=$7
here=$(cd "$(dirname "$0")" && pwd)
key=$here/terminal.key node=$(cat "$here/node.pub")
mkdir -p "$work"
disk=$work/disk.img
rm -f "$disk"  # a new disk: vx disk makes it, its volume empty
mark="persisted-$$-$RANDOM"
call() { timeout 30 "$vx" cpu --key "$key" -k "$node" -c "$1" "127.0.0.1!$port" < /dev/null 2>&1 | tr -d '\r'; }
export -f call
# An app installed from a cpu session: the program a copy of bootfs's, its
# manifest, the mark, `install` and `start` with an argument.
install_app() {
  call 'mkdir -p /data/apps/pa/bin' &&
  call 'cp /bin/launch-app /data/apps/pa/bin/launch-app' &&
  call "echo 'service pa
program launch-app
app Persist App
mount /data fs/volume create' >/data/apps/pa/manifest" &&
  call 'echo fs >/data/apps/pa/grants' &&
  call 'attr /data/apps/pa/bin/launch-app Program:Executable true' &&
  call 'echo install pa >/svc/launcher/ctl' &&
  call 'echo start pa one >/svc/launcher/ctl' &&
  wait_args 'pa|one'
}
# Waits for the app's arguments, as it wrote them, to be $1.
wait_args() {
  for _ in $(seq 1 40); do
    [ "$(call 'cat /data/pa.args')" = "$1" ] && return 0
    sleep 0.5
  done
  return 1
}
# The app listed by the launcher, which read it from the volume at boot,
# then started with another argument.
found_app() {
  for _ in $(seq 1 40); do
    call 'cat /svc/launcher/apps' | grep -q 'Persist App' && break
    sleep 0.5
  done
  call 'cat /svc/launcher/apps' | grep -q 'Persist App' &&
  call 'echo start pa two >/svc/launcher/ctl' &&
  wait_args 'pa|two'
}
# A boot's id, as the app wrote it.
boot_id() { call 'cat /data/pa.boot' | grep -xE '[0-9a-f]{16}'; }
new_boot() {
  local id
  id=$(boot_id) && [ "$id" != "$(cat "$work/boot-id")" ]
}
export -f install_app wait_args found_app boot_id new_boot
export vx key node port mark work

"$qemu" --test "cpu: listening on" --forward "$port:17019" --disk "$disk" --timeout 120 --exits \
  --then 'call "echo $mark >/data/persist" && install_app && boot_id >"$work/boot-id" && sleep 2 && { call poweroff || true; }' \
  "$arch" "$esp" "$work/first" "$edk2" > "$work/first.log" 2>&1 \
  || { echo "boot-persist: the first boot failed"; tail -20 "$work/first.log"; exit 1; }
grep -aq 'croi kernel: powering off' "$work/first/console.log" || { echo "boot-persist: the first boot didn't power off"; exit 1; }
echo "boot-persist: the first boot wrote /data/persist, installed an app and powered off"

"$qemu" --test "cpu: listening on" --forward "$port:17019" --disk "$disk" --timeout 120 \
  --then 'call "cat /data/persist" | grep -qx "$mark" && found_app && new_boot' \
  "$arch" "$esp" "$work/second" "$edk2" > "$work/second.log" 2>&1 \
  || { echo "boot-persist: the second boot didn't find /data/persist, or its id wasn't new"; tail -20 "$work/second.log"; exit 1; }
echo "boot-persist: the second boot read it back, found the app installed and had an id of its own"

"$vx" fsck "$disk"
