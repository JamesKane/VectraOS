#!/usr/bin/env bash
# The loader's boot entry (D187) on the Athanor profile, over nine boots of one firmware variable store. The disk's ESP holds the loader alone, so a boot
# ends at the loader's report; each boot's request is a file on that ESP, gone from it afterwards. Added first, the firmware's own entries behind it as they were; listed; moved last; listed; a malformed request, which changes
# nothing; first again. Always one entry, the others' lines the same. Then an entry for a file on another disk's ESP, as install(8) asks for one: added
# last; for a partition no disk has, reported, the request kept and nothing made; moved first, the others as they were. Correctness only.
#   check-entry.sh ESP-DIR EDK2-DIR CORES LOADER-NAME VX
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; loader="$4"; vx="$5"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export LC_ALL=C ATHANOR_VARS="$work/vars.raw" ATHANOR_NO_DATA=1
fail() { echo "FAIL: $1"; [ -z "${2:-}" ] || cat "$work/$2.log"; exit 1; }
"$vx" disk "$work/esp.img" 64M esp:40M:efi >"$work/make.log" 2>&1 || fail "vx disk: $(cat "$work/make.log")"
for d in EFI EFI/BOOT croi; do "$vx" fat "$work/esp.img@esp" mkdir "$d" || fail "mkdir $d"; done
"$vx" fat "$work/esp.img@esp" put "$esp/EFI/BOOT/$loader" "EFI/BOOT/$loader" || fail "the loader"
export ATHANOR_BOOT_IMAGE="$work/esp.img" ATHANOR_BOOT_ADDR=0x10 ATHANOR_DISK_ADDR=0x11
# boot NAME REQUEST [kept]: its report is $work/NAME.log, without the firmware's messages, which can split a line of the loader's.
boot() {
  printf '%s\n' "$2" >"$work/request"; "$vx" fat "$work/esp.img@esp" put "$work/request" croi/bootentry || fail "$1: the request"
  ATHANOR_KEEP_LOG="$work/$1.raw" "$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" "boot entry: request ${3:-removed}" >"$work/$1.out" 2>&1 \
    || { tail -20 "$work/$1.out"; fail "$1: no report from the loader"; }
  tr -d '\r' <"$work/$1.raw" | awk 'match($0, /MnpAddFreeTxBuf: |Failed to generate random data /) { printf "%s", substr($0, 1, RSTART - 1); next } { print }' \
    | sed -n 's/^.*boot entry: /boot entry: /p' >"$work/$1.log"
  if [ -n "${3:-}" ]; then "$vx" fat "$work/esp.img@esp" cat croi/bootentry | cmp -s - "$work/request" || fail "$1: the request is not kept"
  else ! "$vx" fat "$work/esp.img@esp" ls croi | grep -q bootentry || fail "$1: the request is still there"; fi
}
order() { sed -n 's/^boot entry: BootOrder *//p' "$work/$1.log" | tail -1; }
ours() { sed -n 's/^boot entry: Boot\([0-9A-F]*\) active "VectraOS".*/\1/p' "$work/$1.log"; }
others() { grep '^boot entry: Boot[0-9A-F]* ' "$work/$1.log" | grep -v '"VectraOS"'; }

boot add 'place=first'
added="$(sed -n 's/^boot entry: Boot\([0-9A-F]*\) added, first$/\1/p' "$work/add.log")"
[ -n "$added" ] || fail "no entry added first" add
first="$(order add)"; rest="${first#"$added" }"
[ "$first" = "$added $rest" ] && [ -n "$rest" ] || fail "the order is '$first': want $added, then the firmware's own" add
case " $rest " in *" $added "*) fail "the entry $added is twice in '$first'" ;; esac
boot list1 'list'
[ "$(order list1)" = "$first" ] && [ "$(ours list1)" = "$added" ] || fail "the entry is not kept as it was made" list1
grep -qF "Boot$added active \"VectraOS\" \\EFI\\BOOT\\$loader" "$work/list1.log" || fail "the entry does not point at the loader's own file" list1
[ -n "$(others list1)" ] || fail "no other entry listed" list1
boot last 'place=last'
grep -q "^boot entry: Boot$added reused, last$" "$work/last.log" && [ "$(order last)" = "$rest $added" ] || fail "the entry was not reused, last" last
boot list2 'list'
[ "$(order list2)" = "$rest $added" ] && [ "$(ours list2)" = "$added" ] || fail "not one entry, last" list2
[ "$(others list2)" = "$(others list1)" ] || fail "the other entries changed" list2
boot malformed 'place=middle'
grep -q '^boot entry: malformed request' "$work/malformed.log" || fail "a malformed request is not reported" malformed
boot again 'place=first'
grep -q "^boot entry: Boot$added reused, first$" "$work/again.log" && [ "$(order again)" = "$first" ] || fail "the entry was not reused, first (or the malformed request changed the order)" again

# Another disk's ESP, by its partition's GUID.
"$vx" disk "$work/disk.img" 64M esp:40M:efi >"$work/make.log" 2>&1 && "$vx" fat "$work/disk.img@esp" mkdir EFI && "$vx" fat "$work/disk.img@esp" mkdir EFI/vectra \
  && "$vx" fat "$work/disk.img@esp" put "$esp/EFI/BOOT/$loader" "EFI/vectra/$loader" || fail "the other disk: $(cat "$work/make.log")"
unset ATHANOR_NO_DATA; export ATHANOR_DISK="$work/disk.img"
h="$(dd if="$work/disk.img" bs=1 skip=$((1024 + 16)) count=16 status=none | od -An -tx1 | tr -d ' \n')"
guid="${h:6:2}${h:4:2}${h:2:2}${h:0:2}-${h:10:2}${h:8:2}-${h:14:2}${h:12:2}-${h:16:4}-${h:20:12}"
there() { printf 'place=%s\ntarget=%s:\\EFI\\vectra\\%s' "$1" "$2" "$loader"; }
boot other "$(there last "$guid")"
other="$(sed -n 's/^boot entry: Boot\([0-9A-F]*\) added, last$/\1/p' "$work/other.log")"
[ -n "$other" ] && [ "$other" != "$added" ] || fail "no entry of its own for the other disk's file" other
before="$(order other)"; before="${before% "$other"}"
boot nowhere "$(there first 00000000-1111-2222-3333-444444444444)$'\n'next" kept
grep -q "^boot entry: no partition with the target's GUID" "$work/nowhere.log" || fail "a target no disk has is not reported" nowhere
grep -qE '(added|reused), |resetting' "$work/nowhere.log" && fail "an entry was made for a target no disk has, or the machine reset" nowhere
boot moved "$(there first "$guid")"
grep -q "^boot entry: Boot$other reused, first$" "$work/moved.log" && [ "$(order moved)" = "$other $before" ] || fail "the other entry was not reused, first, before '$before'" moved
echo "ok: the entry added, kept, moved last and first, never twice; the firmware's own as they were"
