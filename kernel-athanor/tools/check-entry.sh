#!/usr/bin/env bash
# The loader's boot entry (D187) on the Athanor profile, over six boots of one firmware variable store. The ESP is the loader alone, so a boot ends at
# the loader's report; each boot's request is a file on that ESP (QEMU's virtual FAT drive keeps no deletion, so that a request acts once is the
# loader's own report). Added first, the firmware's own entries behind it as they were; listed; moved last; listed; a malformed request, which changes
# nothing; first again. Always one entry, the others' lines the same. Correctness only.
#   check-entry.sh ESP-DIR EDK2-DIR CORES LOADER-NAME
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; loader="$4"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export LC_ALL=C ATHANOR_VARS="$work/vars.raw" ATHANOR_NO_DATA=1
mkdir -p "$work/esp/EFI/BOOT" "$work/esp/croi"; cp "$esp/EFI/BOOT/$loader" "$work/esp/EFI/BOOT/$loader"
fail() { echo "FAIL: $1"; [ -z "${2:-}" ] || cat "$work/$2.log"; exit 1; }
# boot NAME REQUEST: its report is $work/NAME.log, without the firmware's messages, which can split a line of the loader's.
boot() {
  printf '%s\n' "$2" >"$work/esp/croi/bootentry"
  ATHANOR_KEEP_LOG="$work/$1.raw" "$here/check-boot-uefi.sh" "$work/esp" "$edk2" "$cores" 'boot entry: request removed' >"$work/$1.out" 2>&1 \
    || { tail -20 "$work/$1.out"; fail "$1: no report from the loader"; }
  tr -d '\r' <"$work/$1.raw" | awk 'match($0, /MnpAddFreeTxBuf: |Failed to generate random data /) { printf "%s", substr($0, 1, RSTART - 1); next } { print }' \
    | sed -n 's/^.*boot entry: /boot entry: /p' >"$work/$1.log"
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
echo "ok: the entry added, kept, moved last and first, never twice; the firmware's own as they were"
