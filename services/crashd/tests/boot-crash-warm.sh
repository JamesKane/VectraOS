#!/usr/bin/env bash
# boot-crash-warm (D191): a kernel panic with croi.panic=warmboot goes into
# the next kernel without a reset: the loader doesn't run again, RAM is the
# same RAM, and the record the panic wrote is printed by the new kernel,
# published by crashd and cleared. Then the new kernel panics again, which
# it can only warm boot into if it armed itself once the record was cleared.
#
#   boot-crash-warm.sh VX QEMU PORT ARCH ESP WORK EDK2

set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
key=$here/../../cpu/tests/terminal.key node=$(cat "$here/../../cpu/tests/node.pub")

fail() { echo "boot-crash-warm: FAILED: $*"; exit 1; }

if [[ ${1:-} == --run ]]; then
  vx=$2 port=$3 work=$4
  console=$work/console.log
  call() { timeout "${2:-60}" "$vx" cpu --key "$key" -k "$node" -c "$1" "127.0.0.1!$port" < /dev/null 2>&1 | tr -d '\r' || true; }
  listening() { grep -c 'cpu: listening on' "$console" || true; }
  count() { grep -c -- "$1" "$console" || true; }

  grep -q 'panic warm boot armed' "$console" || fail "the first kernel didn't arm the panic warm boot"
  loaders=$(count 'croi loader (')
  for n in 1 2; do
    before=$(listening)
    # Wait for crashd to have cleared the last record, so the kernel is armed again.
    for _ in $(seq 1 30); do
      (( $(count 'panic warm boot armed') >= n )) && break
      sleep 1
    done
    call 'echo panic >/crash/ctl' 15 > /dev/null
    for _ in $(seq 1 60); do
      (( $(listening) > before )) && break
      sleep 2
    done
    (( $(listening) > before )) || fail "no boot followed panic $n"
    (( $(count 'croi loader (') == loaders )) || fail "panic $n reset the machine: the loader ran again"
    (( $(count 'panic: warm boot into the next kernel') == n )) || fail "panic $n didn't warm boot"
    (( $(count 'THE PREVIOUS BOOT PANICKED') == n )) || fail "the kernel after panic $n didn't print its record"
    # D196: the panic replayed the quiesce list devmgr registered (every PCI function's bus
    # mastering off, no poll timed out), so the next kernel's devmgr finds none on.
    (( $(count 'croi kernel: panic quiesce: [1-9][0-9]* sets, [1-9][0-9]* writes, [0-9]* polls, 0 timed out') == n )) \
      || fail "panic $n didn't replay the quiesce list"
    for _ in $(seq 1 30); do
      out=$(call 'cat /svc/devmgr/enumeration' 30)
      grep -q '^bus mastering on at start' <<< "$out" && break
      sleep 2
    done
    grep -q '^bus mastering on at start: ' <<< "$out" || { echo "$out"; fail "no cpu session after panic $n's warm boot (the kernel after it didn't start the launcher, or the cpu link is down)"; }
    grep -q '^bus mastering on at start: 0$' <<< "$out" || { echo "$out"; fail "bus mastering was on after panic $n's warm boot"; }
    grep -q '^panic quiesce list: [1-9][0-9]* registered, 0 refused$' <<< "$out" || { echo "$out"; fail "the next kernel's devmgr registered no list"; }
    for _ in $(seq 1 30); do
      out=$(call 'cat /crash/status' 30)
      grep -q '^kernel 1$' <<< "$out" && break
      sleep 2
    done
    grep -q '^kernel 1$' <<< "$out" || { echo "$out"; fail "crashd didn't publish the record of panic $n"; }
    echo "boot-crash-warm: panic $n: warm boot, record printed and published"
  done
  ! grep -q 'resetting' "$console" || fail "something reset the machine"
  out=$(call 'ls /data/crash' 30)
  [[ $(grep -cE '[0-9]+$' <<< "$out") == 2 ]] || { echo "$out"; fail "/data/crash should hold two records"; }
  echo "boot-crash-warm: passed"
  exit 0
fi

vx=$1 qemu=$2 port=$3 arch=$4 esp=$5 work=$6 edk2=$7
mkdir -p "$work"
disk=$work/disk.img
rm -f "$disk"
"$qemu" --test "cpu: listening on" --reboot --forward "$port:17019" --disk "$disk" --timeout 240 \
  --then "$here/boot-crash-warm.sh --run $vx $port $work/vm" \
  "$arch" "$esp" "$work/vm" "$edk2" > "$work/qemu.log" 2>&1 \
  || { grep -a 'boot-crash-warm:' "$work/qemu.log" | tail -20; tail -30 "$work/qemu.log"; exit 1; }
grep -a 'boot-crash-warm:' "$work/qemu.log"
grep -aq 'boot-crash-warm: passed' "$work/qemu.log" || exit 1
"$vx" fsck "$disk"
