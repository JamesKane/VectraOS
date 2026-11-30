#!/bin/bash
D=$(cd "$(dirname "$0")" && pwd)
source "$D/lib.sh"
source "$D/qmp.sh"
sleep 33
tap 788 449
sleep 2
shot f0
# Recent documents submenu
tap 1130 30; tap 1140 121; sleep 1; shot f1
k esc; sleep 1
# Preferences submenu
tap 1130 30; tap 1130 237; sleep 1; shot f2
k esc; sleep 1
# running app menu (rio)
tap 1160 149; sleep 1; shot f3
k esc; sleep 1
# Inspector
tap 1130 30; tap 1113 191; sleep 6; shot g1
# Guide
tap 1130 30; tap 1105 214; sleep 8; shot g2
# Find
tap 1130 30; tap 1100 52; sleep 6; shot g3
