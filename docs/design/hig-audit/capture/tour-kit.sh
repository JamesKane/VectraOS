#!/bin/bash
D=$(cd "$(dirname "$0")" && pwd)
source "$D/lib.sh"
source "$D/qmp.sh"
sleep 33
tap 788 449
sleep 2
tap 1130 30; tap 1130 237; tap 1120 52; sleep 8
shot i1
tap 1130 30; tap 1100 52; sleep 6
shot i2
tap 1130 30; tap 1105 214; sleep 8
shot i3
