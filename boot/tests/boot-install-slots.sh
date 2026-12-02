#!/usr/bin/env bash
# boot-install-slots (update(8), D204): the installed system's A/B slots, trial boots and way
# back, on an NVMe disk that holds another system. The disk is made here with the files the
# installer writes (boot-install runs the installer and the D202 update): our ESP holds build
# 1 in slot a (`croi/`), with the loader at `EFI/vectra` and as the firmware's fallback
# `EFI/BOOT`, so the disk alone starts it. Six boots, each with a terminal that is a cpu
# session (boot-install-slots-terminal.sh):
#
#   first   build 1. Refusals; build 2 staged in slot b as a trial of one start, cancelled, staged again.
#   second  The loader starts build 2 on trial (counting its one start); the launcher commits the boot;
#           `update --rollback` goes back to build 1.
#   third   Build 1 again. Build 3 (which commits by hand) staged in slot b.
#   fourth  Build 3 on trial, uncommitted; an update over it is refused; `update --commit`; build 4
#           (which never commits) staged in slot a.
#   fifth   Build 4 on trial, uncommitted.
#   sixth   Its start was the only one: the loader goes back to build 3, and says so.
#
# After each boot the host reads the disk: the slot record's bytes, each slot's files against the
# builds', that nothing is left beside, and that the other system's files, partition and table
# entries are as they were. Nothing here waits on a clock but hang guards of 60 s: it judges
# states, the loader's lines and the record.
#
#   boot-install-slots.sh QEMU VX ARCH STICK-ESP-DIR EDK2 WORK BUILD-DIR PORT

set -euo pipefail
qemu=$1 vx=$2 arch=$3 stick_esp=$4 edk2=$5 work=$6 build=$7 port=$8
here=$(cd "$(dirname "$0")" && pwd)
export LC_ALL=C
ufs=516e7cb6-6ecf-11d6-8ff8-00022d09712b

rm -rf "$work"
mkdir -p "$work/empty-esp"
nvme=$work/nvme.img
data=$work/data.img
truncate -s 16M "$data"
loader=$stick_esp/EFI/BOOT/BOOTAA64.EFI
kernel=$stick_esp/croi/kernel.elf
esp=vectraos-esp
other=other-esp

fail() { echo "boot-install-slots: $*" >&2; exit 1; }
log() { tr -d '\r' < "$work/$1.raw"; }
# said NAME TEXT: grep reads the whole log (no -q): under pipefail, -q exits at the first match and tr dies of SIGPIPE on a log bigger than the pipe.
said() { log "$1" | grep -aF -- "$2" > /dev/null; }
need() { said "$1" "$2" || { log "$1" | tail -30; fail "$1: the console never said '$2'"; }; }
not() { ! said "$1" "$2" || fail "$1: the console said '$2'"; }
size() { wc -c < "$1" | tr -d ' '; }

# The ESP: two systems (the kernel, the bootfs and the command line, each twice), the loader and a margin, whole MiB.
payload() { echo "$build/bootfs-install-payload${1/#1/}.img"; }
cmdline() { echo "$build/cmdline-install-payload${1/#1/}"; }
bytes=$(( 2 * ($(size "$kernel") + $(size "$(payload 1)") + $(size "$(payload 4)")) + $(size "$loader") ))
mib=$(( bytes / 1048576 + 64 ))
(( mib >= 128 )) || mib=128

# --- the disk ------------------------------------------------------------------------

"$vx" disk "$nvme" $(( mib + 64 + 64 + 64 + 8 ))M "$other:64M:efi" "other:64M:$ufs" "$esp:${mib}M:efi" taisce:64M
for d in EFI EFI/FreeBSD EFI/ubuntu croi; do "$vx" fat "$nvme@$other" mkdir "$d"; done
"$vx" fat "$nvme@$other" put-pattern 2 70000 EFI/FreeBSD/loader.efi
printf 'shim' > "$work/shim"
"$vx" fat "$nvme@$other" put "$work/shim" EFI/ubuntu/shimaa64.efi
"$vx" fat "$nvme@$other" put-pattern 3 40000 croi/croi.20261031
printf 'not ours' > "$work/long"
"$vx" fat "$nvme@$other" put "$work/long" 'Long Named Other File.txt'
"$vx" fat pattern "$work/other.bin" 9 67108864
dd if="$work/other.bin" of="$nvme" bs=1048576 seek=65 conv=notrunc status=none
# What the installer writes, build 1 in slot a.
for d in EFI EFI/vectra EFI/BOOT croi; do "$vx" fat "$nvme@$esp" mkdir "$d"; done
"$vx" fat "$nvme@$esp" put "$loader" EFI/vectra/BOOTAA64.EFI
"$vx" fat "$nvme@$esp" put "$loader" EFI/BOOT/BOOTAA64.EFI
"$vx" fat "$nvme@$esp" put "$kernel" croi/kernel.elf
"$vx" fat "$nvme@$esp" put "$(payload 1)" croi/bootfs.img
"$vx" fat "$nvme@$esp" put "$(cmdline 1)" croi/cmdline
entry_hex() { dd if="$nvme" bs=1 skip=$((1024 + ($1 - 1) * 128)) count=128 status=none | od -An -tx1 | tr -d ' \n'; }
for n in 1 2 3 4; do entry_hex $n > "$work/before.entry$n"; done
dd if="$nvme" bs=512 count=34 status=none > "$work/table.before"

# --- what the host checks after a boot -----------------------------------------------------

sum() { cksum < "$1" | cut -d' ' -f1,2; }
on_esp() { "$vx" fat "$nvme@$esp" cat "$1" | cksum | cut -d' ' -f1,2; }
file_is() { # PATH-ON-ESP FILE WHAT
  [[ $(on_esp "$1") == "$(sum "$2")" ]] || fail "$3: $1 on the ESP is not $2"
}
# slot_is A|B N WHAT: the slot's three files are build N's.
slot_is() {
  local dir=croi
  [[ $1 == b ]] && dir=croi/b
  file_is "$dir/kernel.elf" "$kernel" "$3"
  file_is "$dir/bootfs.img" "$(payload "$2")" "$3"
  file_is "$dir/cmdline" "$(cmdline "$2")" "$3"
}
# record WANT WHAT: the record's six fields (active good booted state tries spare, a byte each, in hex) and its magic.
record() {
  local r
  r=$("$vx" fat "$nvme@$esp" cat croi/slot | od -An -tx1 | tr -d ' \n')
  [[ ${r:0:10} == "5658534c01" ]] || fail "$2: croi/slot isn't a record: $r"
  [[ ${r:10:12} == "$1" ]] || fail "$2: the record's fields are ${r:10:12}, not $1 (active good booted state tries spare)"
}
check_disk() { # WHAT
  local what=$1 f
  file_is EFI/vectra/BOOTAA64.EFI "$loader" "$what"
  file_is EFI/BOOT/BOOTAA64.EFI "$loader" "$what"
  for d in croi croi/b EFI/vectra; do
    "$vx" fat "$nvme@$esp" ls "$d" 2>/dev/null | grep -q '\.new\|\.old' && fail "$what: a .new or .old is left in $d" || true
  done
  # The other system: its files, its partition, and the table entries of every partition.
  "$vx" fat "$nvme@$other" cat EFI/ubuntu/shimaa64.efi | cmp -s - <(printf 'shim') || fail "$what: the other system's shim changed"
  "$vx" fat "$nvme@$other" cat 'Long Named Other File.txt' | cmp -s - <(printf 'not ours') || fail "$what: the other system's long-named file changed"
  "$vx" fat pattern "$work/want" 2 70000
  "$vx" fat "$nvme@$other" cat EFI/FreeBSD/loader.efi | cmp -s - "$work/want" || fail "$what: the other system's loader changed"
  "$vx" fat pattern "$work/want" 3 40000
  "$vx" fat "$nvme@$other" cat croi/croi.20261031 | cmp -s - "$work/want" || fail "$what: the other system's croi file changed"
  dd if="$nvme" bs=1048576 skip=65 count=64 status=none | cmp -s - "$work/other.bin" || fail "$what: the other system's partition changed"
  for n in 1 2 3 4; do [[ $(entry_hex $n) == "$(<"$work/before.entry$n")" ]] || fail "$what: table entry $n changed"; done
  dd if="$nvme" bs=512 count=34 status=none | cmp -s - "$work/table.before" || fail "$what: the partition table changed"
}

# A boot of the disk alone with the terminal of PHASE.
boot() {
  local phase=$1
  "$qemu" --keep --test "cpu: listening on" --forward "$port:17019" --timeout 240 --nvme "$nvme" --disk "$data" \
    --then "$here/boot-install-slots-terminal.sh $phase $vx $port $work $build $loader $kernel" \
    "$arch" "$work/empty-esp" "$work/qemu" "$edk2" > "$work/$phase.raw" 2>&1 \
    || { log "$phase" | tail -30; cat "$work/$phase.update" 2>/dev/null | tail -20; fail "$phase: the boot or its terminal failed"; }
  grep -aE "^boot-install-slots: $phase: " "$work/$phase.raw" || true
  need "$phase" "croi loader: starting kernel"
}

# --- the boots -------------------------------------------------------------------------------

# 1. Build 1, an ESP with no record: the loader says nothing of slots, as it never did.
boot first
log first | grep -a '^slot: ' > /dev/null && fail "first: the loader said something of slots on an ESP with no record"
slot_is a 1 "first"
slot_is b 2 "first"
record 010000010100 "first"
check_disk "first"
echo "boot-install-slots: first: build 1 started silently from an ESP with no record; build 2 is in slot b, staged as a trial of one start"

# 2. The trial starts, is counted before it does, and is committed by the boot; then it is rolled back.
boot second
need second "slot: b, on trial, 0 starts left after this one"
need second "launcher: slot b committed: the boot is good"
slot_is a 1 "second"
slot_is b 2 "second"
record 000001000001 "second"
check_disk "second"
echo "boot-install-slots: second: the loader counted build 2's one start, the launcher committed it, and update --rollback went back to build 1"

# 3. The way back is build 1, in slot a; build 3 is staged over build 2's slot.
boot third
need third "slot: a, committed"
not third "on trial"
slot_is a 1 "third"
slot_is b 3 "third"
record 010000010100 "third"
check_disk "third"
echo "boot-install-slots: third: build 1 started again from the rollback; build 3 is in slot b, staged"

# 4. Build 3 stays on trial, is committed by hand, and build 4 is staged in slot a.
boot fourth
need fourth "slot: b, on trial, 0 starts left after this one"
need fourth "launcher: update.commit=manual: slot b stays on trial until update --commit"
not fourth "launcher: slot b committed"
slot_is a 4 "fourth"
slot_is b 3 "fourth"
record 000101010100 "fourth"
check_disk "fourth"
echo "boot-install-slots: fourth: build 3 stayed on trial until update --commit; build 4 is in slot a, staged"

# 5. Build 4 on trial: its one start is counted, and nothing commits it.
boot fifth
need fifth "slot: a, on trial, 0 starts left after this one"
need fifth "launcher: update.commit=manual: slot a stays on trial until update --commit"
not fifth "launcher: slot a committed"
slot_is a 4 "fifth"
slot_is b 3 "fifth"
record 000100010000 "fifth"
check_disk "fifth"
echo "boot-install-slots: fifth: build 4 started on trial and nothing committed it"

# 6. Out of starts: the loader goes back to the good slot, and says so.
boot sixth
need sixth "slot: the trial of a is out of starts, falling back to b"
slot_is a 4 "sixth"
slot_is b 3 "sixth"
record 010101020000 "sixth"
check_disk "sixth"
echo "boot-install-slots: sixth: build 4's trial ran out of starts and the loader went back to build 3"

echo "boot-install-slots: ok"
