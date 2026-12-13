#!/usr/bin/env bash
# boot-devloop's terminal (vx-install(1), D188): run by qemu.sh --then once
# the cpu image's server listens, as boot-cpu's is. From this machine, with
# vx install as the tests' terminal, two programs go onto the node's volume
# as apps and are started there with arguments:
#
#   boot-devloop.sh VX PORT WORK BUILD
#
# 1. devloop-app, tier 0, with the manifest vx writes: installed, started
#    with two arguments, its log line and status shown.
# 2. A changed build of it over the running one: replaced, started with
#    another argument; the new build's line, not the old one's.
# 3. devloop-t1, tier 1, linked against bootfs's shared libraries, with a
#    manifest of its own: the same, the program from the volume loading
#    lib/ from bootfs.
# 4. What isn't taken: a manifest for another app, a name bootfs has (fs), a
#    manifest with a raw `reload` (D188: an app of the volume has no VMEX).
# 5. Hot reload for an app of the volume (D195): minimal-hot installed with
#    a manifest that says `hot`, version 1 of its frame put in its hot
#    directory with vx reload and the app started, version 2 reloaded over
#    it from here: it runs image 2, its state, the frames drawn, carried
#    on. The launcher makes each image runnable; the app holds no VMEX.

set -euo pipefail
vx=$1 port=$2 work=$3 build=$4
here=$(cd "$(dirname "$0")" && pwd)
key=$here/../../../services/cpu/tests/terminal.key
node=${QEMU_LINE##*key }
node=${node:0:64}
[[ $node =~ ^[0-9a-f]{64}$ ]] || { echo "boot-devloop: no node key in: $QEMU_LINE" >&2; exit 1; }
at="127.0.0.1!$port"

rm -rf "$work/in"
mkdir -p "$work/in/t0/v1" "$work/in/t0/v2" "$work/in/t1/v1" "$work/in/t1/v2"
cp "$build/kernel/devloop1.elf" "$work/in/t0/v1/devloop-app"
cp "$build/kernel/devloop2.elf" "$work/in/t0/v2/devloop-app"
cp "$build/tier1/devloop-t1-v1" "$work/in/t1/v1/devloop-t1"
cp "$build/tier1/devloop-t1-v2" "$work/in/t1/v2/devloop-t1"
cat > "$work/in/t1.manifest" <<'EOF'
# devloop-t1's own manifest: an app, with the volume mounted.
service devloop-t1
program devloop-t1
app Devloop T1
mount /data fs/volume create
EOF
cat > "$work/in/other.manifest" <<'EOF'
service someone-else
program devloop-app
app Other
EOF
cat > "$work/in/hot.manifest" <<'EOF'
service devloop-hot
program devloop-app
app Hot
reload
EOF
mkdir -p "$work/in/hotvol"
cp "$build/kernel/minimalhot.elf" "$work/in/hotvol/minimal-hot"
cp "$build/kernel/libminimalframe.so" "$build/kernel/libminimalframe2.so" "$work/in/"
cat > "$work/in/hotvol.manifest" <<'EOF'
# minimal-hot as an app of the volume: its images are the launcher's to make
# runnable (`hot`), served at /svc/hot; its status goes to the volume.
service hotvol
program minimal-hot
app HotVol
arg /svc/hot/libminimalframe.so
arg /data/apps/hotvol/hot.status
hot
export
mount /data fs/volume create
use windows optional
EOF

fail() {
  echo "boot-devloop: $1" >&2
  [[ -f ${2:-} ]] && { echo "--- what vx showed:" >&2; cat "$2" >&2; }
  exit 1
}
inst() {  # OUT [vx install's options and words]
  local out=$1
  shift
  timeout 120 "$vx" install --key "$key" -k "$node" "$@" > "$out" 2>&1
}
session() {  # COMMAND OUT
  timeout 30 "$vx" cpu --key "$key" -k "$node" -c "$1" "$at" < /dev/null 2>&1 | tr -d '\r' > "$2"
}

# 1. Tier 0.
out=$work/t0a.out
inst "$out" --run "$at" "$work/in/t0/v1/devloop-app" one two || fail "vx install --run of devloop-app failed" "$out"
grep -q 'install: devloop-app: installed at /data/apps/devloop-app' "$out" || fail "devloop-app wasn't installed" "$out"
grep -q 'devloop-app: version 1 args devloop-app|one|two$' "$out" || fail "devloop-app's log line isn't shown" "$out"
grep -q 'install: devloop-app: devloop-app running restarts 0 volume' "$out" || fail "devloop-app isn't running" "$out"
session 'cat /svc/launcher/apps' "$work/apps.out"
grep -q 'devloop-app.*devloop-app.*running.*app' "$work/apps.out" || fail "the launcher doesn't list it running" "$work/apps.out"
echo "boot-devloop: devloop-app, tier 0, installed and running with its arguments"

# 2. A changed build over the running one.
out=$work/t0b.out
inst "$out" --run "$at" "$work/in/t0/v2/devloop-app" three || fail "vx install --run of the changed build failed" "$out"
grep -q 'install: devloop-app: replaced' "$out" || fail "the running copy wasn't replaced" "$out"
grep -q 'devloop-app: version 2 args devloop-app|three$' "$out" || fail "the changed build isn't what runs" "$out"
grep -q 'version 1' "$out" && fail "the old build's line is in the new one's" "$out"
grep -q 'devloop-app running' "$out" || fail "the changed build isn't running" "$out"
echo "boot-devloop: the changed build replaced the running one"

# 3. Tier 1, from the volume, against bootfs's lib/.
grep -aq 'libswiftCore.so' "$work/in/t1/v1/devloop-t1" || fail "devloop-t1 isn't linked against the shared runtime"
out=$work/t1a.out
inst "$out" --run -m "$work/in/t1.manifest" -g fs "$at" "$work/in/t1/v1/devloop-t1" a || fail "vx install --run of devloop-t1 failed" "$out"
grep -q 'devloop-t1: version 1 args devloop-t1|a$' "$out" || fail "devloop-t1 didn't run from the volume" "$out"
grep -q 'devloop-t1 running restarts 0 volume' "$out" || fail "devloop-t1 isn't running" "$out"
session 'cat /svc/launcher/apps' "$work/apps.out"
grep -q 'Devloop T1' "$work/apps.out" || fail "the launcher doesn't list devloop-t1 by its manifest's name" "$work/apps.out"
out=$work/t1b.out
inst "$out" --run "$at" "$work/in/t1/v2/devloop-t1" b c || fail "vx install --run of devloop-t1's changed build failed" "$out"
grep -q 'install: devloop-t1: replaced' "$out" || fail "devloop-t1 wasn't replaced" "$out"
grep -q 'devloop-t1: version 2 args devloop-t1|b|c$' "$out" || fail "devloop-t1's changed build isn't what runs" "$out"
echo "boot-devloop: devloop-t1, tier 1, ran from the volume and was replaced"

# 4. What isn't taken.
out=$work/bad1.out
inst "$out" -m "$work/in/other.manifest" "$at" "$work/in/t0/v1/devloop-app" && fail "a manifest for another app was taken" "$out"
grep -q "its \`service\` is \`someone-else\`, not \`devloop-app\`" "$out" || fail "the manifest's refusal isn't said" "$out"
out=$work/bad2.out
inst "$out" -n fs "$at" "$work/in/t0/v1/devloop-app" && fail "a bootfs service's name was taken" "$out"
out=$work/bad3.out
inst "$out" -n devloop-hot -m "$work/in/hot.manifest" "$at" "$work/in/t0/v1/devloop-app" && fail "a manifest with reload was taken" "$out"
grep -q 'refused devloop-hot' "$out" || fail "the launcher's refusal isn't said" "$out"
out=$work/bad4.out
inst "$out" "$at" "$work/in/t0/v1/devloop-app" with args && fail "arguments without --run were taken" "$out"
echo "boot-devloop: a raw reload, a wrong manifest and a bootfs name are refused"

# 5. Hot reload for an app of the volume.
hot=/data/apps/hotvol/hot.status image=/data/apps/hotvol/hot/libminimalframe.so
status() { session "cat $hot" "$work/hot.status"; cat "$work/hot.status"; }
out=$work/hot0.out
inst "$out" -n hotvol -m "$work/in/hotvol.manifest" -g fs -g windows "$at" "$work/in/hotvol/minimal-hot" || fail "vx install of minimal-hot as hotvol failed" "$out"
out=$work/hot1.out
timeout 60 "$vx" reload --key "$key" -k "$node" "$at" "$work/in/libminimalframe.so" "$image" > "$out" 2>&1 || fail "vx reload of version 1 failed" "$out"
session 'echo start hotvol >/svc/launcher/ctl' "$work/hotstart.out"
for _ in $(seq 50); do
  status | grep -q '^image 1 ' && break
  sleep 0.2
done
status | grep -q '^image 1 loads 1 ' || fail "hotvol doesn't run image 1" "$work/hot.status"
session 'cat /svc/launcher/status' "$work/hotlauncher.out"
grep -q '^hotvol running .*volume' "$work/hotlauncher.out" || fail "hotvol isn't running from the volume" "$work/hotlauncher.out"
echo "boot-devloop: hotvol, an app of the volume, runs image 1"
sleep 0.5
out=$work/hot2.out
timeout 60 "$vx" reload --key "$key" -k "$node" --status $hot "$at" "$work/in/libminimalframe2.so" "$image" > "$out" 2>&1 || fail "vx reload of version 2 failed" "$out"
grep -q 'hot: image 2 loads 2 ' "$out" || fail "version 2 isn't running" "$out"
drawn=$(status | sed -n 's/.* drawn \([0-9]*\).*/\1/p')
(( drawn > 20 )) || fail "the frames drawn didn't carry on (${drawn:-none} drawn)" "$work/hot.status"
echo "boot-devloop: image 2 runs in the app, its state kept ($drawn frames drawn)"

# 6. A tier 1 app linked against other builds of bootfs's libraries than the node's, as after a system update
# (D202): linkstale.elf is one, linktest.elf the same program linked against the node's. The first is refused
# with the reason in the launcher's status, its apps line and the log, and vx install says what to do; installed
# again from a build that matches, it starts.
mkdir -p "$work/in/stale/old" "$work/in/stale/new"
cp "$build/kernel/linkstale.elf" "$work/in/stale/old/stale-app"
cp "$build/kernel/linktest.elf" "$work/in/stale/new/stale-app"
out=$work/stale1.out
inst "$out" --run "$at" "$work/in/stale/old/stale-app" && fail "an app linked against other libraries was said to run" "$out"
grep -q 'install: stale-app: stale-app rebuild needed: libraries changed restarts 0 volume' "$out" || fail "the app's status line isn't the rebuild one" "$out"
grep -q 'rebuild needed: the node.s libraries changed since stale-app was linked' "$out" || fail "vx install doesn't say to rebuild" "$out"
grep -q 'stale-app: rebuild needed: its libraries changed since it was linked' "$out" || fail "the launcher's log line isn't shown" "$out"
session 'cat /svc/launcher/status' "$work/stale.status"
grep -q '^stale-app rebuild needed: libraries changed restarts 0 volume$' "$work/stale.status" || fail "status doesn't say the app needs a rebuild" "$work/stale.status"
session 'cat /svc/launcher/apps' "$work/stale.apps"
grep -qP '^stale-app\tstale-app\trebuild\tapp$' "$work/stale.apps" || grep -q 'stale-app.*rebuild' "$work/stale.apps" || fail "apps doesn't mark the app" "$work/stale.apps"
echo "boot-devloop: an app linked against other libraries is refused, and says rebuild needed in status, apps and the log"
out=$work/stale2.out
inst "$out" --run "$at" "$work/in/stale/new/stale-app" || fail "the rebuilt app didn't start" "$out"
grep -q 'install: stale-app: installed' "$out" || fail "the rebuilt app wasn't installed again" "$out"
grep -q 'stale-app exited 0 restarts 0 volume' "$out" || fail "the rebuilt app didn't run to its end" "$out"
session 'cat /svc/launcher/status' "$work/stale.status"
grep -q 'rebuild needed' "$work/stale.status" && fail "the mark stayed after the rebuild" "$work/stale.status"
echo "boot-devloop: installed again from a build that matches, it runs"
echo "boot-devloop: all passed"
