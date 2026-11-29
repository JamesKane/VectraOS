#!/bin/bash
W=/private/tmp/claude-501/-Users-jkane-Projects-OS-VectraOS/e07ad0bf-6539-44b6-861f-84da40bc2413/scratchpad/work
source $W/lib.sh
source $W/qmp.sh
sleep 33
k ret
sleep 2
tap 300 200
sleep 1
typ "ls /bin"; k ret; sleep 3
shot a-rc
# resize by the right edge, then by the bottom right corner
drag 635 200 735 200
sleep 2
shot b-right-edge
drag 735 433 790 500
sleep 2
shot c-corner
# zoom: leaves Deskbar's corner
tap 83 14
sleep 3
shot d-zoom
tap 83 14
sleep 2
# double click on the tab hides it
dbl 60 14
sleep 2
shot e-hidden
