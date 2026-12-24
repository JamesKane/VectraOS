#!/usr/bin/env bash
# Boots the names variant (check-boot-uefi.sh), whose test program (user/test/swift/NamesSuite.swift) imports this machine's own files from it
# through 9gate, and has its encrypted volume unlocked by its own swarm service. The host is the wire between: a connection the guest makes to
# 10.0.2.100!7564 is one from here to the guest's own port 564, and to 10.0.2.100!17021 one to its own 17021. The
# network reaches nothing else (restrict=on, both forwards on 127.0.0.1).
#   check-names.sh ESP-DIR EDK2-DIR CORES PATTERN...
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
free() { while true; do port=$((20000 + RANDOM % 28000)); nc -z 127.0.0.1 "$port" 2>/dev/null || [ "$port" = "${1:-}" ] || break; done; echo "$port"; }
gate="$(free)"; unlock="$(free "$gate")"
export ATHANOR_NETDEV="user,id=net0,restrict=on,hostfwd=tcp:127.0.0.1:$gate-:564,guestfwd=tcp:10.0.2.100:7564-cmd:$here/relay.sh $gate"
ATHANOR_NETDEV+=",hostfwd=tcp:127.0.0.1:$unlock-:17021,guestfwd=tcp:10.0.2.100:17021-cmd:$here/relay.sh $unlock"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
export ATHANOR_DISK="$work/disk.img"
echo "open sesame" | "${ATHANOR_VX:?}" disk "$ATHANOR_DISK" 64M 'taisce:*' --encrypt >"$work/make.log" 2>&1 || { cat "$work/make.log"; echo "FAIL: vx disk"; exit 1; }
"$here/check-boot-uefi.sh" "$@"
