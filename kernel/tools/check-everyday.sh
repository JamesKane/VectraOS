#!/usr/bin/env bash
# Boots the everyday image (everyday.cmake) with a test's keys, and is its terminal over TCP: every service runs, the desktop's among them, /data is
# in memory though an NVMe disk with a taisce partition is there, and `reboot` tells the services, has the devices quieted and restarts the machine. The
# disk is byte for byte what it was. Every wait is for something the guest says or answers, under the boot's one limit.
#   check-everyday.sh ESP-DIR EDK2-DIR CORES VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"
keys="$here/../../services/cpu/tests"; limit="${ATHANOR_BOOT_SECONDS:-240}"
work="$(mktemp -d)" || exit 1; boot=""
trap '[ -z "$boot" ] || { pkill -P "$boot"; kill "$boot" 2>/dev/null; wait "$boot" 2>/dev/null; }; rm -rf "${work:?}"' EXIT
while true; do port=$((20000 + RANDOM % 28000)); nc -z 127.0.0.1 "$port" 2>/dev/null || break; done
console="$work/console"; : >"$console"
"$vx" disk "$work/nvme.img" 96M 'taisce:*:taisce' >"$work/make.log" 2>&1 || { cat "$work/make.log"; echo "FAIL: vx disk"; exit 1; }
cp "$work/nvme.img" "$work/nvme.before"
export ATHANOR_LOG="$console" ATHANOR_NETDEV="user,id=net0,restrict=on,hostfwd=tcp:127.0.0.1:$port-:17019" ATHANOR_EXPECT_EXIT=1 ATHANOR_NO_LINK=1
export ATHANOR_NVME="everyday=$work/nvme.img"
"$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '^nvme: .* read-only, ' '^fs: /dev/sdZ0/data: made a volume' \
  '^athanor: launcher: reboot: telling the services$' '^devmgr: quiesced$' '^athanor: launcher: rebooting$' &
boot=$!
up() { [ "$SECONDS" -lt "$limit" ] && kill -0 "$boot" 2>/dev/null; }
said() { tr -d '\r' <"$console" | grep -aEq -- "$1"; }
fail() { echo "FAIL: $1"; [ ! -f "${2:-}" ] || { echo "--- what the terminal showed:"; tail -60 "$2"; }; echo "--- the console's end:"; tail -25 "$console"; exit 1; }
node="$(cat "$keys/node.pub")"
cpu() { "$vx" cpu --key "$keys/terminal.key" -k "$node" -r "$work" -c "$2" "127.0.0.1!$port" </dev/null 2>&1 | tr -d '\r' >"$work/$1.out"; }
has() { grep -aqxF -- "$2" "$work/$1.out"; }
while up && ! said '^cpu: listening on '; do sleep 0.1; done
said "^cpu: listening on .*, key $node" || fail "no cpu server with the image's key"
while up && ! said '^net: .* by DHCP$'; do sleep 0.1; done
# The launcher says who holds the hardware once every service has been started.
while up && ! said '^athanor: launcher: hardware: '; do sleep 0.1; done
cpu status 'cat /svc/launcher/status; cat /svc/fs/status; echo mine >/data/file; cat /data/file; ls /bin'
for s in fs ramdisk windows deskbar tracker terminal notices audio net factotum power cpu; do
  grep -aq "^$s running restarts 0" "$work/status.out" || fail "$s doesn't run" "$work/status.out"
done
! grep -aE '^[^ ]+ (exited|failed|refused)' "$work/status.out" || fail "a service ended" "$work/status.out"
has status mine && has status 'device /dev/sdZ0/data' || fail "/data isn't in memory" "$work/status.out"
! grep -aE '(^|/)[a-z0-9-]*-test$' "$work/status.out" || fail "a test program is in the image" "$work/status.out"
cpu down reboot
wait "$boot"; status=$?; boot=""
[ "$status" = 0 ] || exit "$status"
# Nothing is started once the machine goes down, though services end as their devices do.
! tr -d '\r' <"$console" | sed -n '/launcher: reboot: telling/,$p' | grep -aE "^athanor: launcher: .*(started|restart:|answers)" || fail "a service was started on the way down"
cmp "$work/nvme.img" "$work/nvme.before" || fail "the NVMe disk was written"
echo "ok: the everyday desktop runs, is reached, writes no disk, and restarts with its devices quiet"
