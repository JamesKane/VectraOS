#!/bin/bash
# The 1920x1080 tour at a UI scale (run.sh ESP tour-scale.sh 1920x1080): the trusted prompt, the desktop, Deskbar's
# menu and a Preferences window. The scale is Radharc's automatic one (150%) unless SCALE is set, which a terminal
# writes to Radharc's ctl first (`echo scale 100 > /svc/windows/ctl`). Shots are named for it: prompt-150, ...
D=$(cd "$(dirname "$0")" && pwd)
source "$D/lib.sh"
source "$D/qmp.sh"
sleep 33
N=${SCALE:-150}
shot prompt-$N
tap 1083 589
sleep 3
if [ -n "$SCALE" ]; then
  tap 500 300
  typ "echo scale $SCALE > /svc/windows/ctl"; k ret
  sleep 4
fi
shot desktop-$N
# Deskbar's panel is flush in the top right corner; its VectraOS menu is at its top.
if [ "$N" = 100 ]; then tap 1810 14; else tap 1755 20; fi
sleep 1
shot deskbar-menu-$N
k esc
