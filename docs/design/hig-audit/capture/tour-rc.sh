#!/bin/bash
D=$(cd "$(dirname "$0")" && pwd)
source "$D/lib.sh"
source "$D/qmp.sh"
sleep 33
tap 788 449
sleep 2
tap 300 200
typ "ls /bin"; k ret; sleep 3
typ "/bin/time"; k ret; sleep 3
shot h1
typ "echo /data >/mnt/plumb/folder"; k ret; sleep 6
shot h2
# resize the rc window by its corner (content corner at 632,432; grip 12px inside)
drag 626 426 760 520
sleep 2
shot h3
# hover the border/edge: nothing to see, but record pointer on the corner
abs 636 436
sleep 1
shot h4
# zoom box
tap 83 22
sleep 2
shot h5
