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
for s in fs ramdisk windows chords master-stack deskbar tracker terminal notices audio net factotum power cpu; do
  grep -aq "^$s running restarts 0" "$work/status.out" || fail "$s doesn't run" "$work/status.out"
done
! grep -aE '^[^ ]+ (exited|failed|refused)' "$work/status.out" || fail "a service ended" "$work/status.out"
has status mine && has status 'device /dev/sdZ0/data' || fail "/data isn't in memory" "$work/status.out"
! grep -axE '(desktop|log)-test|wedge|ringtest|drive' "$work/status.out" || fail "the test image's programs are in it" "$work/status.out"
# What each service has mapped: a line for each that runs, the desktop's with memory of their own, and no service's share below what is its alone.
cpu memory 'cat /svc/launcher/memory; cat /proc/memory'
grep -aE ' processes ' "$work/memory.out"
for s in fs windows deskbar tracker launcher; do
  grep -aqE "^$s processes [1-9][0-9]* private [1-9][0-9]* share [1-9][0-9]*\$" "$work/memory.out" || fail "no memory of $s" "$work/memory.out"
done
awk '/ processes / { n++; if ($7 < $5) bad = 1; sum += $7 } $1 == "total" { total = $2 } $1 == "free" { free = $2 }
  END { print "the services map " sum " bytes; " total - free " are in use"; exit !(n > 0 && !bad && total > 0 && sum <= total - free) }' "$work/memory.out" \
  || fail "the services' memory doesn't add up" "$work/memory.out"
# ATHANOR_EVERYDAY_APPS: the apps the image has besides, in a tree with tier 1.
# Each app that Deskbar's menu lists (the launcher's `apps`, but for its tests), started as the menu does: its window is on the desktop, or, for one that draws
# on a GPU, it ends saying there is none, as here.
cpu apps 'cat /svc/launcher/apps'
apps="$(awk -F'\t' '$4 == "app" || $4 == "preferences" { print $1 }' "$work/apps.out")"
for a in about guide inspector minimal gpuwindow prefs-appearance prefs-deskbar prefs-grants prefs-keyboard prefs-mouse ${ATHANOR_EVERYDAY_APPS:-}; do
  grep -qx "$a" <<<"$apps" || fail "the app $a isn't in the launcher's list" "$work/apps.out"
done
shows() {
  case "$1" in
    about) echo 'About VectraOS' ;; guide) echo Guide ;; inspector) echo Inspector ;; minimal) echo minimal ;;
    prefs-appearance) echo Appearance ;; prefs-deskbar) echo Deskbar ;; prefs-grants) echo Grants ;; prefs-keyboard) echo Keyboard ;;
    prefs-mouse) echo Mouse ;; gpuwindow) echo '! gpuwindow: the window ended early: ' ;;
    glmark2) echo '! Error: eglInitialize\(\) failed ' ;; vkmark) echo '! Error: vk::createInstance: ' ;;
    *) return 1 ;;
  esac
}
for a in $apps; do shows "$a" >/dev/null || fail "no word here of what the app $a shows"; done
cpu start "start $(echo $apps); echo started \$status"
grep -aqE '^started *$' "$work/start.out" || fail "an app wasn't started" "$work/start.out"
while true; do
  cpu windows 'cat /svc/windows/list'
  waits=""
  for a in $apps; do
    what="$(shows "$a")"
    # Deskbar's panel has the title of its preferences' window.
    n=1; [ "$a" != prefs-deskbar ] || n=2
    case "$what" in "! "*) said "^${what#! }" ;; *) [ "$(grep -acE -- " (focused|-) $what\$" "$work/windows.out")" -ge "$n" ] ;; esac || waits="$waits $a"
  done
  [ -n "$waits" ] || break
  up || fail "no window of:$waits" "$work/windows.out"
done
# The checks that Deskbar's menu leaves out are started by name: each ends saying there is no GPU, but for the CPU's.
run() { cpu "$1" "$2; echo status \$status"; }
ends() { while up && ! said "^athanor: launcher: $1 exited $2"; do sleep 0.1; done; said "^athanor: launcher: $1 exited $2" || fail "$1 didn't end with $2"; }
for t in 'loinnir-test 1' 'compose-cpu 0' ${ATHANOR_EVERYDAY_APPS:+'gl-test 1' 'vulkan-test 1' 'vulkan-present 1' 'compose-test 1'}; do
  run "$t" "start ${t% *}"
  ends $t
done
run twenty 'start twenty'
n=0; while up && [ "$n" -lt 20 ]; do cpu windows 'cat /svc/windows/list'; n="$(grep -acE -- ' (focused|-) w[0-9]+$' "$work/windows.out")"; done
[ "$n" = 20 ] || fail "twenty has $n windows" "$work/windows.out"
if [ -n "${ATHANOR_EVERYDAY_APPS:-}" ]; then
  for t in swift-hello swift-async foundation-test; do
    run "$t" "$t"
    grep -aqE '^status *$' "$work/$t.out" || fail "$t from a terminal" "$work/$t.out"
  done
fi
cpu down reboot
wait "$boot"; status=$?; boot=""
[ "$status" = 0 ] || exit "$status"
# Nothing is started once the machine goes down, though services end as their devices do.
! tr -d '\r' <"$console" | sed -n '/launcher: reboot: telling/,$p' | grep -aE "^athanor: launcher: .*(started|restart:|answers)" || fail "a service was started on the way down"
cmp "$work/nvme.img" "$work/nvme.before" || fail "the NVMe disk was written"
echo "ok: the everyday desktop runs, is reached, writes no disk, and restarts with its devices quiet"
