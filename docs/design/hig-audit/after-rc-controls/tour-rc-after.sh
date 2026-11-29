#!/bin/bash
source /private/tmp/claude-501/-Users-jkane-Projects-OS-VectraOS/e07ad0bf-6539-44b6-861f-84da40bc2413/scratchpad/cap/lib.sh
source /private/tmp/claude-501/-Users-jkane-Projects-OS-VectraOS/e07ad0bf-6539-44b6-861f-84da40bc2413/scratchpad/cap/qmp.sh
sleep 33
tap 788 449
sleep 2
shot a0
tap 300 200
typ "ls /bin"; k ret; sleep 3
shot a1
typ "time ls /lib"; k ret; sleep 3
typ "plumb /data"; k ret; sleep 4
shot a2
typ "time"; k ret; sleep 2
shot a3
