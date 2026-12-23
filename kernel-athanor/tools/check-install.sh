#!/usr/bin/env bash
# install(8) on Athanor, over runs of QEMU with one firmware variable store (the stick and the targets are virtio-blk disks at fixed PCI slots, since a
# boot entry holds its disk's slot):
#   L. the loader of the stick (a raw GPT image with an ESP holding the installer image) lists the firmware's entries.
#   A. the stick boots. Over the cpu link `install` first puts the system into another system's own ESP on one disk, beside its files, keeping the taisce partition there (so its table is
#      not written); then makes an ESP and the taisce partition in the free space of a second disk, which holds another system's ESP with files and a
#      partition of known bytes. Each file is read back, and a request for the boot entry left on the stick. The host then checks both disks: the other
#      systems' files, partitions and table entries byte for byte, and the installed files against the build's.
#   B. the stick boots again: its loader makes the entry, last, sets BootNext and resets (QEMU, -no-reboot, ends).
#   N. the next boot, the stick still in: the firmware starts the installed system (BootNext), and its fs makes a volume in the new taisce partition.
#      update(8) puts another build (another command line) on the ESP, beside the old files; a file is left on the volume.
#   E. the entries again: those of L are there, unchanged, before the new one.
#   G. a request whose target no partition has: reported and kept, no entry made, no reset.
#   F. the same target, first: the entry is reused and moves, the others behind it as they were.
#   C. the target alone, no stick: the firmware starts the second build from its entry, and the volume has the file.
# Written for this tree. Correctness only.
#   check-install.sh INSTALL-ESP-DIR INSTALLED-ESP-DIR EDK2-DIR CORES VX LOADER-NAME
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
iesp="$1"; base="$2"; edk2="$3"; cores="$4"; vx="$5"; loader="$6"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export LC_ALL=C
fail() { echo "FAIL: $*"; exit 1; }
ufs=516e7cb6-6ecf-11d6-8ff8-00022d09712b
stick="$work/stick.img"; target="$work/target.img"; shared="$work/shared.img"
"$here/../../tools/install-stick.sh" "$vx" "$iesp" "$stick" 512M '*' >"$work/stick.log" 2>&1 || { tail -3 "$work/stick.log"; fail "the stick"; }
printf 'shim' >"$work/shim"; printf 'not ours' >"$work/long"; printf 'list\n' >"$work/list"
"$vx" fat pattern "$work/other.bin" 9 134217728
# Another system's disk: its ESP of MIB with files, a partition of known bytes, then what follows.
other() { # IMAGE MIB [PARTITION...]
  local img="$1" mib="$2"; shift 2
  "$vx" disk "$img" 512M "esp:${mib}M:efi" "other:128M:$ufs" "$@" >"$work/make.log" 2>&1 || fail "vx disk: $(tail -2 "$work/make.log")"
  for d in EFI EFI/BOOT EFI/FreeBSD EFI/ubuntu croi; do "$vx" fat "$img@esp" mkdir "$d" || fail "mkdir $d"; done
  "$vx" fat "$img@esp" put-pattern 1 150000 EFI/BOOT/BOOTAA64.EFI
  "$vx" fat "$img@esp" put-pattern 2 70000 EFI/FreeBSD/loader.efi
  "$vx" fat "$img@esp" put "$work/shim" EFI/ubuntu/shimaa64.efi
  "$vx" fat "$img@esp" put "$work/long" 'Long Named Other File.txt'
  "$vx" fat "$img@esp" put-pattern 3 40000 croi/croi.20261031
  dd if="$work/other.bin" of="$img" bs=1048576 seek=$((1 + mib)) conv=notrunc status=none
}
entry_hex() { dd if="$1" bs=1 skip=$((1024 + ($2 - 1) * 128 + $3)) count="$4" status=none | od -An -tx1 | tr -d ' \n'; }
other "$target" 64; other "$shared" 128 taisce:64M
e1="$(entry_hex "$target" 1 0 128)"; e2="$(entry_hex "$target" 2 0 128)"
dd if="$shared" bs=512 count=34 status=none >"$work/table.before"
dd if="$shared" bs=1048576 skip=257 count=64 status=none >"$work/taisce.before"
export ATHANOR_VX="$vx" ATHANOR_LINK_ROOT="$work/fix" ATHANOR_VARS="$work/vars.raw" ATHANOR_BOOT_ADDR=0x10 ATHANOR_DISK_ADDR=0x11 ATHANOR_BOOT_SECONDS=240
# What the update is made of: the same system with another command line.
mkdir "$work/fix"; cp "$base/croi/kernel.elf" "$base/croi/bootfs.img" "$work/fix/"; cp "$base/EFI/BOOT/$loader" "$work/fix/loader.efi"
printf 'athanor.test=handoff athanor.answer=43' >"$work/fix/cmdline2"

same() { "$vx" fat "$1@$2" cat "$3" | cmp -s - "$4" || fail "$5"; }
# The other system's files and partition on IMAGE, whose ESP is of MIB.
check_other() { # IMAGE MIB WHAT
  local spec
  for spec in "1 150000 EFI/BOOT/BOOTAA64.EFI" "2 70000 EFI/FreeBSD/loader.efi" "3 40000 croi/croi.20261031"; do
    set -- "$1" "$2" "$3" $spec; "$vx" fat pattern "$work/want" "$4" "$5"; same "$1" esp "$6" "$work/want" "$3: the other system's $6 differs"
  done
  same "$1" esp EFI/ubuntu/shimaa64.efi "$work/shim" "$3: the other system's shim differs"
  same "$1" esp 'Long Named Other File.txt' "$work/long" "$3: the other system's long-named file differs"
  dd if="$1" bs=1048576 skip=$((1 + $2)) count=128 status=none | cmp -s - "$work/other.bin" || fail "$3: the other system's partition differs"
}
# The build's files on IMAGE's partition ESP.
check_installed() { # IMAGE ESP WHAT CMDLINE
  local f
  same "$1" "$2" "EFI/vectra/$loader" "$base/EFI/BOOT/$loader" "$3: the loader on the ESP is not the build's"
  for f in kernel.elf bootfs.img; do same "$1" "$2" "croi/$f" "$base/croi/$f" "$3: croi/$f on the ESP is not the build's"; done
  same "$1" "$2" croi/cmdline "$4" "$3: croi/cmdline on the ESP is not the build's"
  if command -v fsck_msdos >/dev/null; then
    "$vx" fat "$1@$2" extract "$work/esp.img" && fsck_msdos -n "$work/esp.img" >/dev/null || fail "$3: fsck_msdos finds the ESP unclean"
    rm -f "$work/esp.img"
  fi
}
# The loader's report in boot NAME, without the firmware's messages, which can split its lines.
report() { tr -d '\r' <"$work/$1.raw" | awk 'match($0, /MnpAddFreeTxBuf: |Failed to generate random data /) { printf "%s", substr($0, 1, RSTART - 1); next } { print }' | sed -n 's/^.*boot entry: //p'; }
entries() { report "$1" | grep '^Boot[0-9A-F]* [aimu]' | sort; }
order() { report "$1" | sed -n 's/^BootOrder *//p' | tail -1; }
# A boot of the stick with the request in FILE, to the loader's report.
ask() { # NAME FILE LINE
  "$vx" fat "$stick@esp" put "$2" croi/bootentry
  ATHANOR_KEEP_LOG="$work/$1.raw" ATHANOR_BOOT_IMAGE="$stick" ATHANOR_DISK="$target" \
    "$here/check-boot-uefi.sh" "$iesp" "$edk2" "$cores" "$3" >"$work/$1.out" 2>&1 || { tail -20 "$work/$1.out"; fail "$1: the loader did not say '$3'"; }
}

# L
ask l "$work/list" 'boot entry: request removed'
[ -n "$(order l)" ] && [ -n "$(entries l)" ] || fail "L: the loader listed no entries"
# A (its disks: the stick sdF0, the target sdF1, the shared one sdF2)
ATHANOR_BOOT_IMAGE="$stick" ATHANOR_DISK="$target" ATHANOR_DISK2="$shared" ATHANOR_DISK2_ADDR=0x12 \
ATHANOR_LINK_CMD='install --disk /dev/sdF2 --stick /dev/sdF0 --esp esp --taisce keep --place first --yes; install --disk /dev/sdF1 --stick /dev/sdF0 --esp new --taisce rest --place last --yes' \
ATHANOR_LINK_EXPECT='install: kept /dev/sdF2/taisce' ATHANOR_LINK_ALSO='bootentry: place=first' ATHANOR_LINK_ALSO2='bootentry: place=last' \
  "$here/check-boot-uefi.sh" "$iesp" "$edk2" "$cores" '^cpu: session ended' || fail "A: the installer did not pass"
check_other "$shared" 128 "A, another's ESP"; check_installed "$shared" esp "A, another's ESP" "$base/croi/cmdline"
dd if="$shared" bs=512 count=34 status=none | cmp -s - "$work/table.before" || fail "A: the shared disk's table was written, though there was nothing to make"
dd if="$shared" bs=1048576 skip=257 count=64 status=none | cmp -s - "$work/taisce.before" || fail "A: the kept taisce partition changed"
rm -f "$shared"
check_other "$target" 64 A; check_installed "$target" vectraos-esp A "$base/croi/cmdline"
[ "$(entry_hex "$target" 1 0 128)" = "$e1" ] && [ "$(entry_hex "$target" 2 0 128)" = "$e2" ] || fail "A: the other system's table entries changed"
"$vx" fat "$stick@esp" cat croi/bootentry >"$work/request"
grep -q '^place=last$' "$work/request" && grep -q '^next$' "$work/request" && grep -q '^target=' "$work/request" || fail "A: the request on the stick is '$(cat "$work/request")'"

# B
ATHANOR_KEEP_LOG="$work/b.raw" ATHANOR_BOOT_IMAGE="$stick" ATHANOR_DISK="$target" ATHANOR_EXPECT_EXIT=1 \
  "$here/check-boot-uefi.sh" "$iesp" "$edk2" "$cores" 'boot entry: Boot[0-9A-F]+ added, last$' 'boot entry: resetting$' || fail "B: the entry was not made"
ours="$(report b | sed -n 's/^Boot\([0-9A-F]*\) added, last$/\1/p')"
[ "$(order b)" = "$(order l) $ours" ] || fail "B: BootOrder is '$(order b)': want '$(order l)', then $ours"
"$vx" fat "$stick@esp" ls croi | grep -q bootentry && fail "B: the request is still on the stick"
# N
T=/mnt/term/root
ATHANOR_BOOT_IMAGE="$stick" ATHANOR_DISK="$target" ATHANOR_LINK_CMD="echo kept >/data/kept; update --no-slot 'kernel=$T/kernel.elf' 'bootfs=$T/bootfs.img' 'cmdline=$T/cmdline2' 'loader=$T/loader.efi'; ls /mnt/esp/croi; poweroff" \
  ATHANOR_LINK_EXPECT='update: passed: 4 files replaced' ATHANOR_LINK_ALSO='beside the old' ATHANOR_LINK_ENDS=1 ATHANOR_EXPECT_EXIT=1 \
  "$here/check-boot-uefi.sh" "$base" "$edk2" "$cores" '^fs: /dev/sdF1/taisce: made a volume$' '^athanor: launcher: powering off' \
  || fail "N: the installed system did not start by BootNext and take an update"
check_other "$target" 64 N; check_installed "$target" vectraos-esp N "$work/fix/cmdline2"
"$vx" fat "$target@vectraos-esp" ls croi | grep -q '\.new\|\.old' && fail "N: the update left a .new or .old"
# E
ask e "$work/list" 'boot entry: request removed'
[ -z "$(comm -23 <(entries l) <(entries e))" ] || fail "E: an entry that was there changed or is gone: $(comm -23 <(entries l) <(entries e))"
entries e | grep -qF "Boot$ours active \"VectraOS\" \\EFI\\vectra\\$loader" || fail "E: no active entry for \\EFI\\vectra\\$loader: $(entries e)"
[ "$(order e)" = "$(order b)" ] || fail "E: BootOrder is '$(order e)', was '$(order b)'"
# G
printf 'place=first\ntarget=00000000-1111-2222-3333-444444444444:\\EFI\\vectra\\%s\nnext\n' "$loader" >"$work/nowhere"
ask g "$work/nowhere" 'boot entry: request kept'
report g | grep -q "^no partition with the target's GUID" || fail "G: the target that isn't there is not reported: $(report g)"
report g | grep -qE '(added|reused), |^resetting' && fail "G: an entry was made, or the machine reset: $(report g)"
"$vx" fat "$stick@esp" cat croi/bootentry | cmp -s - "$work/nowhere" || fail "G: the request is not kept"
# F
sed 's/^place=last$/place=first/; /^next$/d' "$work/request" >"$work/first"
ask f "$work/first" 'boot entry: request removed'
report f | grep -q "^Boot$ours reused, first$" && [ "$(order f)" = "$ours $(order l)" ] || fail "F: the entry was not reused and moved first: $(report f)"

# C
ATHANOR_BOOT_IMAGE="$target" ATHANOR_BOOT_ADDR=0x11 ATHANOR_NO_DATA=1 ATHANOR_LINK_CMD='cat /data/kept' ATHANOR_LINK_EXPECT=kept \
  "$here/check-boot-uefi.sh" "$base" "$edk2" "$cores" '^athanor: cmdline 38 bytes: "athanor.test=handoff athanor.answer=43"$' '^fs: /dev/sdF0/taisce: mounted the volume$' '^cpu: session ended' \
  || fail "C: the updated system did not start"
echo "ok: installed beside two other systems, the entry made, kept and moved, the installed system started, updated and started again"
