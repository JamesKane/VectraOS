#!/usr/bin/env bash
# Boots the net variant (check-boot-uefi.sh) with a network card on QEMU's user network and is the host's half of its test program
# (user/test/swift/NetSuite.swift): a TCP connection the guest makes to a listener here, and one made from here to the guest's, 20000 lines
# each way on both, compared byte for byte. nc ends as soon as it has read the other side's end, whatever it still has to send, so on the first
# connection the guest ends first, once it has everything (the listener's input is held open); on the second the caller here does.
#   check-net.sh ESP-DIR EDK2-DIR CORES PATTERN...
# The network reaches nothing but this script: restrict=on keeps the guest from the host and beyond, its DHCP server answers all the same, and the
# two explicit forwards, both to 127.0.0.1, are all that is let through: 10.0.2.100!7000 to the listener, and a port here to the guest's 7001.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"; boot=""; listener=""; caller=""; feeder=""
trap 'for p in $boot $listener $caller $feeder; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; rm -rf "$work"' EXIT
free_port() {
  local port
  while true; do
    port=$((20000 + RANDOM % 28000))
    nc -z 127.0.0.1 "$port" 2>/dev/null || { echo "$port"; return; }
  done
}
lines() { awk -v who="$1" 'BEGIN { for (i = 0; i < 20000; i++) print who, i }'; }
out="$(free_port)"; in="$(free_port)"
while [ "$in" = "$out" ]; do in="$(free_port)"; done
lines "host out" >"$work/host-out"; lines "guest out" >"$work/guest-out"
lines "host in" >"$work/host-in"; lines "guest in" >"$work/guest-in"
mkfifo "$work/held"; exec 9<>"$work/held"      # open here for good, so its reader never reads an end
nc -l 127.0.0.1 "$out" <"$work/held" >"$work/got-out" 9>&- &
listener=$!
cat "$work/host-out" >&9 &
feeder=$!
: >"$work/console"
export ATHANOR_LOG="$work/console"
# A forward to a command: slirp runs one for each connection, so the guest's end and the listener's each reach the other.
export ATHANOR_NETDEV="user,id=net0,restrict=on,hostfwd=tcp:127.0.0.1:$in-:7001,guestfwd=tcp:10.0.2.100:7000-cmd:nc 127.0.0.1 $out"
"$here/check-boot-uefi.sh" "$@" 9>&- &
boot=$!
while kill -0 "$boot" 2>/dev/null; do
  if tr -d '\r' <"$work/console" | grep -q "^nettest: listening on 7001$"; then
    nc 127.0.0.1 "$in" <"$work/host-in" >"$work/got-in" &
    caller=$!
    break
  fi
  sleep 0.1
done
wait "$boot"; status=$?; boot=""
[ "$status" = 0 ] || { echo "check-net: the boot failed ($status); bytes here, got of sent: $(wc -c "$work"/{got,guest}-{out,in} 2>/dev/null | awk '{ printf "%s ", $1 }')"; exit "$status"; }
# The guest passed, so it has sent its ends and had them acknowledged: each nc has only to read what has arrived. (The cap is for one that hangs.)
[ -n "$caller" ] || { echo "check-net: the guest never listened"; exit 1; }
for _ in $(seq 100); do kill -0 "$listener" 2>/dev/null || kill -0 "$caller" 2>/dev/null || break; sleep 0.1; done
for p in listener caller; do
  if kill -0 "${!p}" 2>/dev/null; then echo "check-net: the $p didn't see the guest's end"; exit 1; fi
done
listener=""; caller=""
cmp "$work/guest-out" "$work/got-out" || { echo "check-net: the listener's bytes differ"; exit 1; }
cmp "$work/guest-in" "$work/got-in" || { echo "check-net: the caller's bytes differ"; exit 1; }
echo "check-net: both connections whole, both ways, both ends seen"
