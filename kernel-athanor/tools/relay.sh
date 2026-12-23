#!/usr/bin/env bash
# What QEMU runs for a connection the guest makes to a guestfwd address: carries it to PORT of this machine (check-names.sh). QEMU gives it one
# socket as its input and output. It is bash's own /dev/tcp and cat, as each system's nc does something else with such a socket. Once this machine's
# side has ended, it ends, and the guest sees that.
#   relay.sh PORT
exec 3<>"/dev/tcp/127.0.0.1/$1" || exit 1
cat <&0 >&3 &
cat <&3
kill "$!" 2>/dev/null
