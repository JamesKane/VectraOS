#!/usr/bin/env bash
# boot-install's terminal for the update (update(8), vx-update(1), D202): run by
# qemu.sh --then once the installed system's cpu server listens, as boot-cpu's
# is. The system on the disk is the first build; from here, with vx update as
# the tests' terminal, it is put to the second:
#
#   boot-install-update.sh VX PORT WORK BOOTFS2 CMDLINE2 KERNEL LOADER
#
# 1. What the node is: the first build (lib/update/marker), the esp service's
#    status, and the ESP at /mnt/esp holding the system the installer wrote.
# 2. The ESP is a right: an app of the volume that asks for the esp service is
#    refused its install, and the same app without it is not.
# 3. vx update --no-slot puts the second build's loader, kernel, bootfs and command line
#    on the ESP, all beside the old (the ESP the installer made has the room
#    for two copies), read back, renamed; the output says passed.
# 4. vx update --in-place puts the command line over the old one.
#
# The host checks the disk after QEMU ends, and boots it.

set -euo pipefail
# --after VX PORT WORK: the disk booted again, alone: it is the second build, with its ESP and the app it had.
after=
if [[ $1 == --after ]]; then
  after=1
  shift
fi
vx=$1 port=$2 work=$3 bootfs2=${4:-} cmdline2=${5:-} kernel=${6:-} loader=${7:-}
here=$(cd "$(dirname "$0")" && pwd)
tests=$here/../../services/cpu/tests
key=$tests/terminal.key
node=${QEMU_LINE##*key }
node=${node:0:64}
[[ $node =~ ^[0-9a-f]{64}$ ]] || { echo "boot-install: update: no node key in: $QEMU_LINE" >&2; exit 1; }
[[ $node == "$(cat "$tests/node.pub")" ]] || { echo "boot-install: update: the node's key isn't its image's: $QEMU_LINE" >&2; exit 1; }
at="127.0.0.1!$port"

fail() {
  echo "boot-install: update: $1" >&2
  [[ -f ${2:-} ]] && { echo "--- what vx showed:" >&2; cat "$2" >&2; }
  exit 1
}
call() { timeout 60 "$vx" cpu --key "$key" -k "$node" -c "$1" "$at" < /dev/null 2>&1 | tr -d '\r'; }

if [[ -n $after ]]; then
  [[ $(call 'cat /lib/update/marker') == "build 2" ]] || fail "the disk didn't start the second build: $(call 'cat /lib/update/marker')"
  call 'cat /svc/esp/status' > "$work/esp.status"
  grep -q '^read-write$' "$work/esp.status" || fail "the second build's esp service isn't read-write" "$work/esp.status"
  call 'ls /mnt/esp/croi' > "$work/esp.ls"
  grep -q '\.new\|\.old' "$work/esp.ls" && fail "the ESP has a .new or .old" "$work/esp.ls"
  call 'cat /svc/launcher/apps' > "$work/apps.out"
  grep -q 'espfree' "$work/apps.out" || fail "the app of the volume didn't survive the update" "$work/apps.out"
  echo "boot-install: update: the disk started the second build, its ESP served, the volume's app there"
  exit 0
fi

# 1. The node.
[[ $(call 'cat /lib/update/marker') == "build 1" ]] || fail "the node isn't the first build: $(call 'cat /lib/update/marker')"
call 'cat /svc/esp/status' > "$work/esp.status"
grep -q '^read-write$' "$work/esp.status" || fail "the esp service isn't read-write" "$work/esp.status"
call 'ls /mnt/esp/croi' > "$work/esp.ls"
for f in kernel.elf bootfs.img cmdline; do grep -q "$f" "$work/esp.ls" || fail "/mnt/esp/croi has no $f" "$work/esp.ls"; done
call 'ls /mnt/esp/EFI' > "$work/esp.efi"
grep -q 'vectra' "$work/esp.efi" || fail "/mnt/esp/EFI has no vectra" "$work/esp.efi"
grep -q 'FreeBSD\|ubuntu' "$work/esp.efi" && fail "the node's ESP is another system's" "$work/esp.efi"
echo "boot-install: update: the node runs build 1, its esp service has the installed system's ESP, read-write"

# 2. An app of the volume may not have the ESP.
call 'mkdir -p /data/apps/espgrab/bin /data/apps/espfree/bin && cp /bin/install-check /data/apps/espgrab/bin/install-check && cp /bin/install-check /data/apps/espfree/bin/install-check' > /dev/null
call "attr /data/apps/espgrab/bin/install-check Program:Executable true && attr /data/apps/espfree/bin/install-check Program:Executable true" > /dev/null
call "echo 'service espgrab
program install-check
app Grab
use esp' >/data/apps/espgrab/manifest && echo 'service espfree
program install-check
app Free' >/data/apps/espfree/manifest" > /dev/null
call 'echo install espgrab >/svc/launcher/ctl' > "$work/grab.out"
grep -qi 'error' "$work/grab.out" || fail "the launcher installed an app that uses the esp service" "$work/grab.out"
call 'echo install espfree >/svc/launcher/ctl' > "$work/free.out"
grep -qi 'error' "$work/free.out" && fail "the launcher refused the same app without the esp service" "$work/free.out"
call 'cat /svc/launcher/apps' > "$work/apps.out"
grep -q 'espfree' "$work/apps.out" && ! grep -q 'espgrab' "$work/apps.out" || fail "the apps listed aren't the one that doesn't use the esp" "$work/apps.out"
echo "boot-install: update: an app of the volume that asks for the esp service is refused, the same app without it is installed"

# 3. vx update, every file beside the old.
timeout 280 "$vx" update --key "$key" -k "$node" --no-slot --loader "$loader" --kernel "$kernel" --bootfs "$bootfs2" --cmdline "$cmdline2" "$at" \
  > "$work/update1.out" 2>&1 || fail "vx update failed" "$work/update1.out"
grep -q '^update: passed: 4 files replaced' "$work/update1.out" || fail "the update didn't pass" "$work/update1.out"
for f in croi/kernel.elf croi/bootfs.img croi/cmdline; do
  grep -q "update: $f: [0-9]* bytes, beside the old" "$work/update1.out" || fail "$f wasn't written beside the old" "$work/update1.out"
done
grep -q 'bytes, beside the old' "$work/update1.out" && grep -q 'IN PLACE' "$work/update1.out" && fail "a file was written in place where the room is for two copies" "$work/update1.out"
grep -q 'read back whole' "$work/update1.out" || fail "the update doesn't say it read the files back" "$work/update1.out"
call 'ls /mnt/esp/croi' > "$work/esp.ls"
grep -q '\.new\|\.old' "$work/esp.ls" && fail "the update left a .new or .old" "$work/esp.ls"
echo "boot-install: update: vx update put the second build's four files beside the old, read back and renamed"

# 4. In place.
timeout 120 "$vx" update --key "$key" -k "$node" --in-place --cmdline "$cmdline2" "$at" > "$work/update2.out" 2>&1 \
  || fail "vx update --in-place failed" "$work/update2.out"
grep -q 'croi/cmdline: [0-9]* bytes, IN PLACE' "$work/update2.out" || fail "--in-place wasn't in place" "$work/update2.out"
grep -q '^update: passed: 1 file replaced' "$work/update2.out" || fail "the in-place update didn't pass" "$work/update2.out"
echo "boot-install: update: --in-place wrote the command line over the old one, read back"
