#!/bin/bash
# guarded.sh LOCK COMMAND-FILE        (on brimstone; brimstone-run.sh copies it there)
#
# Runs COMMAND-FILE under zsh in a session of its own, whose id goes into
# LOCK/session so that it can be ended whole, and watches the memory:
# brimstone is shared, and running it out of memory takes it down for all.
# It starts only with BRIM_START_GB available (16) and ends the session if
# less than BRIM_FLOOR_GB is left (6). Exits with the command's status, or
# 75 if memory was too low to start or to go on.
set -u
lock=$1 file=$2
avail() { awk '/^MemAvailable/ {print int($2 / 1048576)}' /proc/meminfo; }
have=$(avail)
if ((have < ${BRIM_START_GB:-16})); then
  echo "guarded: only $have GB of memory available: not started"
  exit 75
fi
rm -f "$lock/session" "$lock/low"
setsid --wait bash -c 'echo $$ > "$1/session"; exec zsh -o pipefail "$2"' _ "$lock" "$file" &
run=$!
# Its session's id, once it has written it: nothing can be ended before.
session=
while kill -0 "$run" 2>/dev/null; do
  [[ -n $session ]] || session=$(cat "$lock/session" 2>/dev/null)
  have=$(avail)
  if [[ -n $session ]] && ((have < ${BRIM_FLOOR_GB:-6})); then
    # Until it is gone: something may start while the rest is ended.
    [[ -e $lock/low ]] || echo "guarded: $have GB of memory left: ending this run"
    signal=TERM
    [[ -e $lock/low ]] && signal=KILL
    touch "$lock/low"
    pkill -$signal -s "$session"
  fi
  sleep 2
done
wait "$run"
status=$?
# Whatever it left behind (a QEMU of a test that was cut off).
pkill -KILL -s "$(cat "$lock/session")" 2>/dev/null
[[ -e $lock/low ]] && exit 75
exit "$status"
