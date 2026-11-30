#!/bin/bash
# QMP helpers: absolute pointer on the virtio tablet (0..32767 across the screen).
QMP=${QMP:-${TMPDIR:-/tmp}/hig-qmp.sock}
W=${SCREEN_W:-1280}; H=${SCREEN_H:-800}
qmp() { # JSON...
  { echo '{"execute":"qmp_capabilities"}'; for j in "$@"; do echo "$j"; sleep 0.05; done; sleep 0.2; } | nc -U "$QMP" >/dev/null 2>&1
}
abs() { # x y in pixels
  local ax=$(( $1 * 32767 / (W - 1) )) ay=$(( $2 * 32767 / (H - 1) ))
  qmp "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"abs\",\"data\":{\"axis\":\"x\",\"value\":$ax}},{\"type\":\"abs\",\"data\":{\"axis\":\"y\",\"value\":$ay}}]}}"
  sleep 0.3
}
btn() { # down|up
  local d=true; [ "$1" = up ] && d=false
  qmp "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"btn\",\"data\":{\"button\":\"left\",\"down\":$d}}]}}"
}
tap() { abs "$1" "$2"; btn down; sleep 0.2; btn up; sleep 0.8; }
drag() { abs "$1" "$2"; btn down; sleep 0.3; abs "$3" "$4"; sleep 0.3; btn up; sleep 0.8; }
dbl() { abs "$1" "$2"; local d='{"execute":"input-send-event","arguments":{"events":[{"type":"btn","data":{"button":"left","down":true}}]}}' u='{"execute":"input-send-event","arguments":{"events":[{"type":"btn","data":{"button":"left","down":false}}]}}'; qmp "$d" "$u" "$d" "$u"; sleep 1; }
