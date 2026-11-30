#!/bin/bash
# The 1920x1080 tour (run.sh ESP tour-1080.sh 1920x1080): the screenshots in ../1920x1080/.
D=$(cd "$(dirname "$0")" && pwd)
source "$D/lib.sh"
source "$D/qmp.sh"
sleep 33
shot prompt
tap 1083 589
sleep 3
tap 1810 14; sleep 1; shot deskbar-menu
k esc; sleep 1
tap 1810 14; tap 1618 211; sleep 1; shot preferences-submenu
k esc; sleep 1
tap 1780 119; sleep 1; shot app-menu
k esc; sleep 1
tap 1810 14; tap 1636 184; sleep 7
tap 1810 14; tap 1626 160; sleep 9; shot guide-inspector
tap 1810 14; tap 1602 15; sleep 7
tap 1810 14; tap 1618 211; tap 1450 211; sleep 7; shot find-appearance
