#!/usr/bin/env bash
# A developer's loop over a node of the test's (check-cpu.sh runs it while the cpu image is up): programs built here are put on the node's volume as
# apps with `vx install` and started there, and a hot image with `vx reload`. In order:
#   1. A program with the manifest vx writes, installed and started with two arguments: its own line of the log and its status are shown.
#   2. A changed build over the running one: replaced, with another argument; the new build's line, not the old one's.
#   3. What isn't taken: a manifest for another app, a name of the image's own services, a manifest that asks for `programs`, arguments without --run, a file without the stamp of the
#      kernel's interface.
#   4. An app linked against another build of the image's libraries is refused with the reason, in vx's words and in the launcher's status; from a
#      build that matches it runs to its end.
#   5. minimal-hot under its own manifest: `vx reload` puts its first image there and it runs; the second takes over, with the frames drawn kept; one whose
#      state is laid out another way is refused, twice over, and the next good one runs.
#   devloop.sh VX PORT WORK PROGRAMS-DIR
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
vx="$1"; at="127.0.0.1:$2"; at="${at/:/!}"; work="$3"; built="$4"
keys="$here/../../services/cpu/tests"; node="$(cat "$keys/node.pub")"
in="$work/in"; mkdir -p "$in/v1" "$in/v2" "$in/old" "$in/new" "$in/hot"
cp "$built/devloop1" "$in/v1/devloop-app"; cp "$built/devloop2" "$in/v2/devloop-app"
cp "$built/link-stale" "$in/old/stale-app"; cp "$built/link-test" "$in/new/stale-app"
cp "$built/minimal-hot" "$in/hot/"; cp "$built/libminimalframe.so" "$built/libminimalframe2.so" "$built/libminimalframe3.so" "$in/"
printf 'service someone-else\nprogram devloop-app\napp Other\n' >"$in/other.manifest"
printf 'service devloop-asks\nprogram devloop-app\napp Asks\nprograms\n' >"$in/asks.manifest"
out=""
fail() { echo "FAIL: devloop: $1"; [ ! -f "$out" ] || { echo "--- what vx showed:"; tail -20 "$out"; }; exit 1; }
# run NAME COMMAND [ARG...]: vx COMMAND with the test's keys, its output in NAME.out, which `has` looks in.
run() { out="$work/$1.out"; "$vx" "$2" --key "$keys/terminal.key" -k "$node" "${@:3}" </dev/null >"$out" 2>&1; }
session() { out="$work/$1.out"; "$vx" cpu --key "$keys/terminal.key" -k "$node" -c "$2" "$at" </dev/null 2>&1 | tr -d '\r' >"$out"; }
has() { grep -aEq -- "$1" "$out"; }

run t0 install --run "$at" "$in/v1/devloop-app" one two || fail "vx install --run failed"
has 'install: devloop-app: installed at /data/apps/devloop-app' || fail "it wasn't installed"
has 'devloop-app: version 1 args devloop-app\|one\|two$' || fail "its log line isn't shown"
has 'install: devloop-app: devloop-app running restarts 0 volume' || fail "it isn't running"
run t1 install --run "$at" "$in/v2/devloop-app" three || fail "vx install --run of the changed build failed"
has 'install: devloop-app: replaced' || fail "the running copy wasn't replaced"
has 'devloop-app: version 2 args devloop-app\|three$' && ! has 'version 1' || fail "the changed build isn't what runs"
echo "ok: a program built here installed on the volume and started, and a changed build in its place"

run bad1 install -m "$in/other.manifest" "$at" "$in/v1/devloop-app" && fail "a manifest for another app was taken"
has "its .service. is .someone-else., not .devloop-app." || fail "the manifest's refusal isn't said"
run bad2 install -n fs "$at" "$in/v1/devloop-app" && fail "the name of a service of the image's was taken"
run bad3 install -n devloop-asks -m "$in/asks.manifest" "$at" "$in/v1/devloop-app" && fail "an app that asks to make code was taken"
has 'refused devloop-asks' || fail "the launcher's refusal isn't said"
run bad4 install "$at" "$in/v1/devloop-app" with args && fail "arguments without --run were taken"
run bad5 install -n none "$at" "$built/libminimalframe.dir/libminimalframe-swift.o" && fail "a file without the stamp of the kernel's interface was taken"
has 'libminimalframe-swift.o was built for another system or an older one: build it again and install it again$' || fail "why it is refused isn't said"
run bad6 reload "$at" "$built/libminimalframe.dir/libminimalframe-swift.o" /data/none.so && fail "an image without the stamp was reloaded"
has 'reload: libminimalframe-swift.o was built for another system' || fail "why the image is refused isn't said"
echo "ok: another app's manifest, a service's name, the right to make code, stray arguments and another system's file are refused"

run stale1 install --run "$at" "$in/old/stale-app" && fail "an app linked against other libraries was said to run"
has 'install: stale-app: stale-app rebuild needed: built for another system restarts 0 volume' || fail "its status isn't the rebuild one"
has "rebuild needed: stale-app was built for another system than the node.s or an older one" || fail "vx doesn't say to rebuild"
run stale2 install --run "$at" "$in/new/stale-app" || fail "the rebuilt app didn't start"
has 'stale-app exited 0 restarts 0 volume' || fail "the rebuilt app didn't run to its end"
echo "ok: an app linked against other libraries is refused until it is built again"

hot=/data/apps/minimal-hot/hot.status; image=/data/apps/minimal-hot/hot/libminimalframe.so
run hot0 install -m "$here/../../sdk/examples/minimal/hot/minimal-hot.manifest" -g fs -g windows "$at" "$in/hot/minimal-hot" || fail "vx install of minimal-hot failed"
run hot1 reload "$at" "$in/libminimalframe.so" "$image" || fail "vx reload of the first image failed"
session hot2 "echo start minimal-hot >/svc/launcher/ctl; while(! ~ loads \`{cat $hot >[2=1]}) sleep 1; cat $hot"
has '^image 1 loads 1 ' || fail "minimal-hot doesn't run its first image"
run hot3 reload --status "$hot" "$at" "$in/libminimalframe2.so" "$image" || fail "vx reload of the second image failed"
has 'hot: image 2 loads 2 ' || fail "the second image isn't running"
read -r frames drawn < <(sed -n 's/.*hot: .* frames \([0-9]*\) drawn \([0-9]*\).*/\1 \2/p' "$out")
[ "${frames:-0}" -gt 1 ] && [ "$frames" = "$drawn" ] || fail "its state wasn't kept: ${drawn:-none} drawn of ${frames:-none} frames"
for i in 1 2; do
  run "hot4-$i" reload --status "$hot" "$at" "$in/libminimalframe3.so" "$image" && fail "an image whose state is laid out another way was said to run, time $i"
  has 'hot: image 2 loads 2 .* refused ' || fail "its refusal isn't said, time $i"
done
run hot5 reload --status "$hot" "$at" "$in/libminimalframe.so" "$image" || fail "vx reload of an image after a refused one failed"
has 'hot: image 1 loads 3 ' || fail "the image after the refused one isn't running"
session end 'echo kill minimal-hot >/svc/launcher/ctl; echo kill devloop-app >/svc/launcher/ctl'
echo "ok: an app takes a new image from here while it runs, its state kept"
