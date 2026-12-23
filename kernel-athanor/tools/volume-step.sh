#!/usr/bin/env bash
# The volume image with a step named: a copy of ESP-DIR at OUT-DIR whose command line has `volume-run.step=STEP` (volume-run(8)) and any WORDs. The image is
# the same but for that file. OUT-DIR must not be there.
#   volume-step.sh ESP-DIR OUT-DIR STEP [WORD...]
set -euo pipefail
esp="$1"; out="$2"; step="$3"; shift 3
case "$step" in count|files|wait) ;; *) echo "volume-step.sh: no step '$step': count, files or wait"; exit 1;; esac
[ ! -e "$out" ] || { echo "volume-step.sh: $out is there"; exit 1; }
! grep -q 'volume-run\.' "$esp/croi/cmdline" || { echo "volume-step.sh: $esp names a step already"; exit 1; }
cp -Rc "$esp" "$out" 2>/dev/null || { rm -rf "$out"; cp -R "$esp" "$out"; }
line="$(tr -d '\n' <"$esp/croi/cmdline") volume-run.step=$step"
for w in "$@"; do line="$line $w"; done
printf '%s\n' "$line" >"$out/croi/cmdline"
