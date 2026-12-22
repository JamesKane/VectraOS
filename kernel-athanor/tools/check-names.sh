#!/usr/bin/env bash
# Boots the names variant (check-boot-uefi.sh), whose test program (user/test/swift/NamesSuite.swift) imports this machine's own files from it
# through 9gate. The host is the wire between: a connection the guest makes to 10.0.2.100!7564 is one from here to the guest's own port 564. The
# network reaches nothing else (restrict=on, both forwards on 127.0.0.1).
#   check-names.sh ESP-DIR EDK2-DIR CORES PATTERN...
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
while true; do
  port=$((20000 + RANDOM % 28000))
  nc -z 127.0.0.1 "$port" 2>/dev/null || break
done
export ATHANOR_NETDEV="user,id=net0,restrict=on,hostfwd=tcp:127.0.0.1:$port-:564,guestfwd=tcp:10.0.2.100:7564-cmd:nc 127.0.0.1 $port"
exec "$here/check-boot-uefi.sh" "$@"
