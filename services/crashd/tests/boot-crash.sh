#!/usr/bin/env bash
# boot-crash (D191): crash records, on the cpu image with a disk, through a
# cpu session. In one boot a program crashes (bin/crash-victim) and its
# record is checked: the fault address, the backtrace, the objects; proc(4)
# shows the process Broken with its registers; it is released, and a second
# crash is held until crashd lets it go on its own; a storm of the same
# crash stays within crashd's bounds. Then the kernel is panicked on
# purpose (croi.halt_on_panic=false, so the machine resets itself, and
# qemu.sh --reboot lets it): the next boot prints the panic record and
# crashd publishes it to /data/crash; a third boot, from a reset that isn't a
# panic, shows it was cleared.
#
#   boot-crash.sh VX QEMU PORT ARCH ESP WORK EDK2

set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
key=$here/../../cpu/tests/terminal.key node=$(cat "$here/../../cpu/tests/node.pub")

fail() { echo "boot-crash: FAILED: $*"; exit 1; }

if [[ ${1:-} == --run ]]; then
  vx=$2 port=$3 work=$4
  console=$work/console.log
  call() { timeout "${2:-60}" "$vx" cpu --key "$key" -k "$node" -c "$1" "127.0.0.1!$port" < /dev/null 2>&1 | tr -d '\r' || true; }
  # `has TEXT WHAT`: the text is in $out.
  has() { grep -qE -- "$1" <<< "$out" || { printf "%s\n" "$out" > "$work/last.out"; echo "$out" | head -70; fail "$2"; }; }
  listening() { grep -c 'cpu: listening on' "$console" || true; }
  boots() { grep -c 'croi loader (' "$console" || true; }

  # --- A user crash, held, seen in /proc, released.
  out=$(call 'crash-victim null &
while(! ls /data/crash/1) sleep 1
sleep 1
echo MARK-status
cat /crash/status
echo MARK-proc
for(p in `{ls /proc}) {
  echo proc $p
  cat $p/status
  cat $p/regs
}
echo MARK-release
echo release all >/crash/ctl
sleep 2
echo MARK-after
cat /crash/status
echo MARK-records
ls /data/crash
echo MARK-file
cat /data/crash/1')
  has '^held [0-9]+ crash-victim record 1 ' 'crashd holds the crashed process'
  has '^volume yes' 'crashd has the volume'
  has '^crash-victim +none +Broken ' 'proc shows the held process Broken'
  has '^thread [0-9]+$' "proc's regs gives its stopped thread"
  has '^(pc|rip) 0x' "regs names the program counter"
  after=${out#*MARK-after}
  grep -q '^held ' <<< "${after%%MARK-records*}" && { echo "$out" | tail -40; fail "the process is still held after release all"; }
  rec=${out#*MARK-file}
  printf "%s\n" "$rec" > "$work/user-record.txt"
  has 'crash=user pid=[0-9]+ tid=[0-9]+ program=crash-victim time=[0-9]+ exception=fatal-page-fault address=0x10 pc=0x[0-9a-f]+' \
    'the record names the fault and its address'
  has '^\[registers\]' 'the record has registers'
  has '^thread [0-9]+ \(faulted\)$' 'the record marks the faulting thread'
  n=$(grep -cE '^[0-9]+ 0x[0-9a-f]+ bin/crash-victim\+0x[0-9a-f]+$' <<< "$rec" || true)
  (( n >= 3 )) || { echo "$rec" | tail -30; fail "the backtrace has $n frames in bin/crash-victim, want 3 or more"; }
  has '^0x[0-9a-f]+ 0x[0-9a-f]+ r-x 0x[0-9a-f]+ bin/crash-victim$' 'the record lists the loaded objects'
  echo "boot-crash: a crash is recorded ($n frames), held, Broken in /proc, and released"

  # --- A second crash is held until crashd lets it go; the first's bounds hold under a storm.
  call 'crash-victim jump &
sleep 1' 30 > /dev/null
  out=$(call 'for(i in 1 2 3 4 5 6 7 8 9 10) { crash-victim null & }
sleep 6
echo MARK-status
cat /crash/status
echo MARK-records
ls /data/crash' 90)
  has '^crashes [0-9]+ merged ([5-9]|[1-9][0-9]+) ' 'repeated crashes merge into one record'
  held=$(grep -c '^held ' <<< "${out%%MARK-records*}" || true)
  (( held <= 4 )) || { echo "$out" | tail; fail "$held processes held at once, the bound is 4"; }
  records=$(sed -n '/MARK-records/,$p' <<< "$out" | grep -cE '(^|/)[0-9]+$' || true)
  (( records >= 2 && records <= 4 )) || { echo "$out" | tail; fail "$records records after the storm, expected 2 to 4"; }
  echo "boot-crash: a storm of 10 crashes made $((records)) records and held $held"
  # Six crashes of different causes: four are held, the others recorded and released.
  out=$(call 'for(i in 1 2 3 4 5 6) { crash-victim site $i & }
sleep 5
echo MARK-status
cat /crash/status' 60)
  held=$(grep -c '^held ' <<< "${out#*MARK-status}" || true)
  (( held == 4 )) || { echo "$out" | tail -20; fail "$held processes held after six distinct crashes, the bound is 4"; }
  has '^crashes [0-9]+ ' 'crashd counts the crashes'
  echo "boot-crash: six distinct crashes: $held held, the rest recorded and released"
  # The hold ends on its own, 30 s after the crash.
  for _ in $(seq 1 30); do
    out=$(call 'cat /crash/status' 30)
    grep -q '^held ' <<< "$out" || break
    sleep 2
  done
  grep -q '^held ' <<< "$out" && { echo "$out"; fail "held processes weren't released by themselves within 60 s"; }
  echo "boot-crash: the holds ended by themselves"

  # --- The kernel panics on purpose; the machine resets itself.
  before=$(boots)
  call 'echo panic >/crash/ctl' 15 > /dev/null
  for _ in $(seq 1 90); do
    (( $(boots) > before )) && (( $(listening) >= 2 )) && break
    sleep 2
  done
  (( $(boots) > before )) || fail "the machine didn't reset after the panic"
  grep -q 'THE PREVIOUS BOOT PANICKED' "$console" || fail "the next boot didn't print the panic record"
  grep -q 'test panic (system_powerctl TEST_PANIC)' "$console" || fail "the printed record lacks the panic's message"
  grep -qE '^  \[backtrace\]' "$console" || fail "the printed record has no backtrace"
  echo "boot-crash: the next boot printed the previous boot's panic"
  # crashd publishes it once /data is up.
  for _ in $(seq 1 30); do
    out=$(call 'cat /crash/status
echo MARK-records
ls /data/crash' 30)
    grep -q '^kernel 1$' <<< "$out" && break
    sleep 2
  done
  has '^kernel 1$' 'crashd published the kernel record'
  last=$(sed -n '/MARK-records/,$p' <<< "$out" | grep -oE '[0-9]+$' | sort -n | tail -1)
  out=$(call "cat /data/crash/$last")
  printf "%s\n" "$out" > "$work/kernel-record.txt"
  has '^crash=kernel arch=[a-z0-9]+ sequence=1 overwritten=0 ' "record $last is the kernel's"
  has 'message=test_panic_\(system_powerctl_TEST_PANIC\)' "the record has the panic's message"
  has '^\[backtrace\]' 'the kernel record has a backtrace'
  has '^\[log\]' 'the kernel record has the log'
  n=$(sed -n '/^\[backtrace\]/,/^\[log\]/p' <<< "$out" | grep -cE '^0x[0-9a-f]+$' || true)
  (( n >= 3 )) || { echo "$out" | head -40; fail "the kernel backtrace has $n frames, want 3 or more"; }
  echo "boot-crash: the kernel's record is in /data/crash ($n frames)"

  # --- A reset that isn't a panic: the region was cleared, nothing is published again.
  before=$(boots)
  call 'reboot' 15 > /dev/null
  for _ in $(seq 1 90); do
    (( $(boots) > before )) && break
    sleep 2
  done
  (( $(boots) > before )) || fail "the machine didn't reset on request"
  for _ in $(seq 1 60); do
    (( $(listening) >= 3 )) && break
    sleep 2
  done
  (( $(listening) >= 3 )) || fail "the third boot never listened"
  [[ $(grep -c 'THE PREVIOUS BOOT PANICKED' "$console") == 1 ]] || fail "the third boot printed a panic again"
  out=$(call 'cat /crash/status')
  has '^kernel 0$' 'the third boot published no kernel record'
  echo "boot-crash: passed"
  exit 0
fi

vx=$1 qemu=$2 port=$3 arch=$4 esp=$5 work=$6 edk2=$7
mkdir -p "$work"
disk=$work/disk.img
rm -f "$disk"
"$qemu" --test "cpu: listening on" --reboot --forward "$port:17019" --disk "$disk" --timeout 290 \
  --then "$here/boot-crash.sh --run $vx $port $work/vm" \
  "$arch" "$esp" "$work/vm" "$edk2" > "$work/qemu.log" 2>&1 \
  || { grep -a 'boot-crash:' "$work/qemu.log" | tail -20; tail -30 "$work/qemu.log"; exit 1; }
grep -a 'boot-crash:' "$work/qemu.log"
grep -aq 'boot-crash: passed' "$work/qemu.log" || exit 1
"$vx" fsck "$disk"
