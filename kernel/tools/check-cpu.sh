#!/usr/bin/env bash
# Boots the cpu image with a test's keys and is the terminal of its cpu server (cpu(8)), over TCP: `vx cpu` and `vx remote boot` from this machine.
# In order, each once the last is done: sessions two at a time, each pair open together; each service's files are those its manual page names; the
# manual, the scripts of /bin and rc's builtins as a session has them; a build pushed to /dev/bin runs in place of the boot image's once its service
# is restarted; a session dials out through its terminal's /net; `net` restarted under the server comes back, and the server answers after it; programs built here are
# installed, replaced and hot reloaded (devloop.sh); the clock is set by hand; `vx remote boot` hands the node to
# this image's kernel and bootfs with another command line, and the new boot's server answers with the node's key, its volume and the clock as it was set. The guest then
# reboots, and QEMU must end by itself. Every wait is for something the guest says or answers, under the boot's one limit.
#   check-cpu.sh ESP-DIR EDK2-DIR CORES VX PLUMBER-ELF
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
esp="$1"; edk2="$2"; cores="$3"; vx="$4"; plumber="$5"; programs="$(dirname "$plumber")"
keys="$here/../../services/cpu/tests"
limit="${ATHANOR_BOOT_SECONDS:-240}"
work="$(mktemp -d)"; boot=""
trap '[ -z "$boot" ] || { pkill -P "$boot"; kill "$boot" 2>/dev/null; wait "$boot" 2>/dev/null; }; rm -rf "$work"' EXIT
while true; do port=$((20000 + RANDOM % 28000)); nc -z 127.0.0.1 "$port" 2>/dev/null || break; done
console="$work/console"; root="$work/root"; mkdir "$root"; : >"$console"
cp "$plumber" "$root/plumber"
export ATHANOR_LOG="$console" ATHANOR_NETDEV="user,id=net0,restrict=on,hostfwd=tcp:127.0.0.1:$port-:17019" ATHANOR_EXPECT_EXIT=1
"$here/check-boot-uefi.sh" "$esp" "$edk2" "$cores" '2x:^cpu: listening on tcp!\*!17019, key [0-9a-f]+$' '^athanor: warm boot 1$' \
  '^athanor: cmdline [0-9]+ bytes: "athanor.answer=43"$' '^athanor: launcher: rebooting$' &
boot=$!
up() { [ "$SECONDS" -lt "$limit" ] && kill -0 "$boot" 2>/dev/null; }
said() { tr -d '\r' <"$console" | grep -aEq -- "$1"; }
fail() {
  echo "FAIL: $1"
  [ ! -f "${2:-}" ] || { echo "--- what the terminal showed:"; tail -20 "$2"; }
  echo "--- the console's end:"; tail -25 "$console"
  exit 1
}
node="$(cat "$keys/node.pub")"
# cpu NAME COMMAND: a session, its output in NAME.out. `retry`: again until one runs it.
cpu() { "$vx" cpu --key "$keys/terminal.key" -k "$node" -r "$root" -c "$2" "127.0.0.1!$port" </dev/null 2>&1 | tr -d '\r' >"$work/$1.out"; }
has() { grep -aqxF -- "$2" "$work/$1.out"; }

while up && ! said '^cpu: listening on '; do sleep 0.1; done
said "^cpu: listening on .*, key $node" || fail "no cpu server with the image's key"
# (QEMU takes a call before the guest has an address, and then holds it for a minute or more.)
while up && ! said '^net: .* by DHCP$'; do sleep 0.1; done

# Two at once, five times over: the first stays until the second, which starts once it is running, has written the file it waits for. (Not dialled
# in the same instant: QEMU's forwarded port holds one call waiting.)
for i in 1 2 3 4 5; do
  n=$(tr -d '\r' <"$console" | grep -ac '^cpu: session from [^ ]*$')
  cpu first "echo one $i; while(! ~ \`{cat /data/meet} $i) sleep 1; echo one saw two $i" &
  first=$!
  while up && [ "$(tr -d '\r' <"$console" | grep -ac '^cpu: session from [^ ]*$')" -le "$n" ]; do sleep 0.1; done
  cpu second "echo $i >/data/meet; echo two $i"
  wait "$first"
  has second "two $i" || fail "the second of two sessions at once failed, pair $i" "$work/second.out"
  has first "one saw two $i" || fail "the first of two sessions at once failed, pair $i" "$work/first.out"
done
echo "ok: five pairs of sessions, each open at once"

# The services' files against the manual: a file a page's FILES names under /svc/SERVICE is there, for each service here, and a service named so has
# no other, but what a page of its own (one of its name, or that says /svc/SERVICE) lists without the path. (A name with a parameter, <...>, claims nothing; one whose text says it takes a `grant` need not be there, as cpu has few.)
cpu trees 'ls -d /svc/*; echo --; ls /svc/*'
sed '/^--$/,$d' "$work/trees.out" | sed -n 's,^/svc/,,p' | sort >"$work/services"
sed '1,/^--$/d' "$work/trees.out" | grep -a '^/svc/[^/]*/[^/]*$' | sort >"$work/served"
awk 'function put(  i) { for (i in item) print item[i], (granted ? "granted" : "always"); split("", item); granted = 0 }
     FNR == 1 { put(); on = 0 } /^# / { put(); on = ($0 == "# FILES"); next }
     on && /^: / { put(); n = split($0, part, "`"); for (i = 2; i <= n; i += 2) if (part[i] ~ /^\/svc\/[^\/<]+\/[^<]+$/) { split(part[i], at, "/"); item[i] = "/svc/" at[3] "/" at[4] } }
     on && /`grant / { granted = 1 } END { put() }' \
  "$here"/../../man/[1-8]/* | sort -u | while read -r file when; do s="${file#/svc/}"; ! grep -qxF "${s%%/*}" "$work/services" || echo "$file $when"; done >"$work/claims"
cut -d' ' -f1 "$work/claims" | sort -u >"$work/named"
sed -n 's/ always$//p' "$work/claims" | sort -u >"$work/needed"
[ "$(wc -l <"$work/services")" -ge 8 ] && [ -s "$work/named" ] || fail "no services' files to compare" "$work/trees.out"
comm -23 "$work/needed" "$work/served" >"$work/absent"
cut -d/ -f3 "$work/named" | sort -u | while read -r s; do grep "^/svc/$s/" "$work/served"; done | sort | comm -13 "$work/named" - | while read -r file; do
  s="${file#/svc/}"; f="${s#*/}"; s="${s%%/*}"
  grep -lE "/svc/$s([^a-z0-9]|\$)" "$here"/../../man/[1-8]/* >"$work/pages"; ls "$here"/../../man/[1-8]/"$s" >>"$work/pages" 2>/dev/null
  xargs grep -hE "^(:|-) .*\`$f[\`/]" <"$work/pages" >/dev/null || echo "$file"
done >"$work/unnamed"
[ ! -s "$work/absent" ] || fail "files a manual page names, and no service has" "$work/absent"
[ ! -s "$work/unnamed" ] || fail "files a service has, and no manual page names" "$work/unnamed"
echo "ok: the $(wc -l <"$work/named" | tr -d ' ') files the manual names are the services'"

cpu manual "man -w lookman; lookman launcher service grant; x=\`{man 6 manifest}; ~ \$x(1) 'MANIFEST(6)' && echo page"
has manual /lib/man/1/man && has manual "man 6 manifest # the launcher's service manifests" && has manual page || fail "man and lookman" "$work/manual.out"
echo "ok: man and lookman find a page"

# What a file refuses, its writer hears; a script says how it is used; and the log is readable.
cpu refused 'echo restart nobody >/svc/launcher/ctl || echo launcher refused; echo nonsense >/svc/machine/ctl || echo machine refused; restart || echo usage told; dd -if /dev/kprint -bs 4096 -count 1'
has refused 'launcher refused' && has refused 'machine refused' && has refused 'usage: restart service ...' && has refused 'usage told' || fail "a refusal went unheard" "$work/refused.out"
grep -aEq "^\[[0-9]+\.[0-9]+\] " "$work/refused.out" || fail "no line of the log" "$work/refused.out"
echo "ok: refusals are heard, and the log is read"

# rc's builtins over the services: attributes on the volume, environment groups and namespaces of its own, and sigexit.
cpu attrs 'echo >/data/set; attr /data/set Test:Delay 250; attr /data/set Test:Delay; attr -d /data/set Test:Delay; attr /data/set Test:Delay || echo none'
has attrs 250 && has attrs none || fail "attributes on /data" "$work/attrs.out"
cpu forks "x=1; rfork e; rc -c 'x=2; echo inner \$x'; echo outer \$x; @{rfork n; bind /lib/man /data; ls -d /data/index}; ls -d /data/index || echo back; @{rfork N; cat /lib/man/index || echo gone}; rfork E; rc -c 'echo E \$#x'; rc -c '{rfork F; echo never}'; fn sigexit { echo bye }; echo end"
has forks 'inner 2' && has forks 'outer 1' && has forks /data/index && has forks back && has forks gone && has forks 'E 0' && has forks end && has forks bye && ! has forks never || fail "rc's rfork and sigexit" "$work/forks.out"
# Programs are the namespace's: none without a /bin, another tree's where one is bound there, and the image's again once it is back.
cpu bins "@{rfork N; ls || echo no ls; echo builtin}; @{rfork n; bind /bin /data; bind /lib/man /bin; ls || echo hidden; bind /data /bin; ls -d /bin/ls}; ls -d /bin/cat"
has bins 'no ls' && has bins builtin && has bins hidden && has bins /bin/ls && has bins /bin/cat || fail "rc's programs aren't its namespace's" "$work/bins.out"
# What an rc passes one it starts, by the environment they share: lists, functions and what the other sets; and rc -e.
cpu passed "x=(a 'b c'); fn f { echo f \$* }; rc -c 'echo count \$#x; f z; y=2; rc -c true'; rc -c 'echo shared \$y'; rc -e -c 'echo begun; ~ a b; echo never'; ~ \$status *'no match' && echo stopped"
has passed 'count 2' && has passed 'f z' && has passed 'shared 2' && has passed begun && has passed stopped && ! has passed never || fail "what rc passes to rc" "$work/passed.out"
cpu files 'mkdir /data/d; echo hello >/data/x; cp /data/x /data/y; mv /data/y /data/z; cp /data/z /data/d; cat /data/d/z; ls -d /data/y || echo moved; rm /data/x /data/z /data/d/z; rm /data/d; ls -d /data/x || echo removed; ls -d /data/d || echo no directory'
has files hello && has files moved && has files removed && has files 'no directory' || fail "files on /data" "$work/files.out"
echo "ok: rc's attributes, rforks and sigexit, its programs its namespace's, what it passes to another, and files on /data"

# The plumber reads its own rules, so one that lists them has started.
cpu push 'cp /mnt/term/root/plumber /dev/bin/plumber && echo restart plumber >/svc/launcher/ctl && while(! ~ pushed `{cat /svc/launcher/status}) sleep 1; cat /svc/launcher/status; ls /mnt/plumb; echo pushed: $status'
grep -aq '^plumber [a-z]* restarts 1 pushed$' "$work/push.out" && has push /mnt/plumb/rules || fail "a pushed plumber didn't run in place of the boot image's" "$work/push.out"
echo "ok: a pushed build runs once its service is restarted"

# Its own forwarded port, which the node's stack can't reach by itself: the call comes back to the cpu server, from QEMU's side.
cpu dial 'bind -b /mnt/term/net /net; { n=`{cat <[0=3]}; echo connect 127.0.0.1!'"$port"' >[1=3]; echo remote `{cat /net/tcp/$n/remote}; echo junk >/net/tcp/$n/data; echo close >[1=3]; cat /net/tcp/$n/data; echo hung up } <>[3] /net/tcp/clone'
has dial "remote 127.0.0.1!$port" && has dial "hung up" || fail "a session didn't dial out through its terminal" "$work/dial.out"
said '^cpu: refused 10\.0\.2\.2!' || fail "the call through the terminal didn't reach the cpu server" "$work/dial.out"
echo "ok: a session dials out through its terminal's network"

# The session goes with the network it came over, so its end isn't waited for.
cpu restart 'echo restart net >/svc/launcher/ctl; echo asked: $status' &
while up && ! said '^athanor: launcher: net exited '; do sleep 0.1; done
said '^athanor: launcher: net exited ' || fail "net wasn't restarted" "$work/restart.out"
while up; do cpu status 'cat /svc/launcher/status'; has status 'net running restarts 1' && break; sleep 0.5; done
has status 'net running restarts 1' || fail "net didn't come back under the cpu server" "$work/status.out"
has status 'cpu running restarts 0' || fail "the cpu server didn't outlive net's restart" "$work/status.out"
echo "ok: net restarted, and the cpu server answers over it"

"$here/devloop.sh" "$vx" "$port" "$work" "$programs" || fail "the developer's loop"

# No driver has a clock here, so ctl sets the machine's alone.
cpu clock 'echo set 2031-02-30T04:05:06Z >/svc/time/ctl || echo no such day; echo set 2031-02-03T04:05:06Z >/svc/time/ctl && cat /svc/time/status; date'
has clock 'no such day' && has clock 'set by hand 2031-02-03T04:05:06Z utc 1927857906000000000' && grep -aq '^2031-02-03 04:' "$work/clock.out" || fail "the clock set by hand" "$work/clock.out"
echo "ok: the clock is set by hand"

cpu keep 'echo kept over a warm boot >/data/kept; cat /data/kept'
has keep 'kept over a warm boot' || fail "no file written to /data" "$work/keep.out"
"$vx" remote boot --key "$keys/terminal.key" -k "$node" --kernel "$esp/croi/kernel.elf" --bootfs "$esp/croi/bootfs.img" "127.0.0.1!$port" \
  'athanor.answer=43' </dev/null 2>&1 | tr -d '\r' >"$work/warm.out"
grep -aq '^vx remote boot: back on cpu ' "$work/warm.out" || fail "vx remote boot didn't come back to a new boot" "$work/warm.out"
cpu after 'cat /data/kept; cat /svc/time/status; date; reboot'
has after 'kept over a warm boot' || fail "/data didn't keep its file over the warm boot" "$work/after.out"
grep -aq '^found 2031-02-03T04:' "$work/after.out" && grep -aq '^2031-02-03 04:' "$work/after.out" || fail "the clock wasn't kept as it was set over the warm boot" "$work/after.out"
echo "ok: vx remote boot hands the node to a new kernel and bootfs, and its volume and its clock are kept"
wait "$boot"; status=$?; boot=""
exit "$status"
