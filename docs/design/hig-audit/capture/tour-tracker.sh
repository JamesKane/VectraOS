#!/bin/bash
D=$(cd "$(dirname "$0")" && pwd)
source "$D/lib.sh"
source "$D/qmp.sh"
sleep 33
tap 788 449
sleep 2
tap 1130 30; tap 1100 52; sleep 6
dbl 190 343
sleep 5
shot j1
# the Find window's Edit menu
tap 195 84
sleep 1
shot j2
