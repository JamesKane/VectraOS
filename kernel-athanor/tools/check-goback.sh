#!/usr/bin/env bash
# One volume under both kernels, there and back: what lets the board return to Croi. Croi (a build of main, in a checkout of its own, which this only
# reads) makes the volume, fills it, installs an app and changes settings; the board's Athanor image (volume.cmake) mounts it on an NVMe disk laid out
# as the board's, finds all of it, writes, and is ended with writes under way; it boots again, finds what was durable, and writes; Croi mounts it,
# finds both kernels' files, runs its app, and writes; then Athanor once more; then the image's own run (volume-run(8)) and Croi, twice. `vx fsck` of both checkouts passes after every boot but the one ended,
# and no byte outside the volume changes. Not a ctest: this tree builds no Croi. Correctness only.
#   check-goback.sh CROI-CHECKOUT CROI-ARCH-BUILD ESP-DIR EDK2-DIR     (as: VectraOS VectraOS/build/arm64 build/arm64/esp-athanor-volume /usr/share/edk2)
# ATHANOR_VX: this tree's vx. ATHANOR_ARCH: arm64 (the default) or amd64. GOBACK_KEEP=DIR: the logs and the disks are left there.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
croi="$1"; built="$2"; esp="$3"; edk2="$4"; arch="${ATHANOR_ARCH:-arm64}"
vx="${ATHANOR_VX:?}"; croivx="$croi/.build/debug/vx"
if [ -n "${GOBACK_KEEP:-}" ]; then work="$GOBACK_KEEP"; mkdir -p "$work"; else work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT; fi
named=0be1a5c1-e4ef-11f1-9e3d-c0742bf94234; ufs=516e7cb6-6ecf-11d6-8ff8-00022d09712b
first=75776; end=272384; sectors=327680; disk="$work/samsung.img"
fail() { echo "FAIL: $*"; exit 1; }
fill() { yes "another system's bytes $1 $2" | head -c $(($3 * 512)) | dd of="$1" bs=512 seek="$2" conv=notrunc 2>/dev/null; }
outside() { { head -c $((first * 512)) "$disk"; tail -c +$((end * 512 + 1)) "$disk"; } | shasum -a 256; }
# sound WHEN: both checkouts' fsck pass, and nothing outside the volume changed.
sound() {
  for v in "$vx" "$croivx"; do "$v" fsck "$disk" </dev/null >"$work/fsck.log" 2>&1 || { cat "$work/fsck.log"; fail "$1: $v fsck"; }; done
  [ "$(outside)" = "$before" ] || fail "$1: the disk was written outside the volume"
  echo "ok: $1: the volume is sound, and nothing else of the disk changed"
}

# The board's second disk: a blank partition, on which Croi makes the volume, among other systems' partitions, all of them and the gaps a pattern.
rm -f "$disk"
"$vx" disk "$disk" 160M "abyssefi:8M:$ufs" "abyssroot:24M:$ufs" "vectrastore:4M:$ufs" "taisce:96M:taisce:$named" "vectraos-esp:8M:$ufs" --blank >"$work/make.log" 2>&1 ||
  { cat "$work/make.log"; fail "vx disk"; }
fill "$disk" 34 $((first - 34)); fill "$disk" $end $((sectors - 33 - end))
before="$(outside)"

# croi NAME COMMAND-FILE: boots Croi's cpu image on the disk, runs the file's lines, a session each, and powers off. What they print is in NAME.out.
port="${GOBACK_PORT:-27971}"; key="$croi/services/cpu/tests/terminal.key"; node="$(cat "$croi/services/cpu/tests/node.pub")"
# (A copy: QEMU's FAT drive is writable.)
rm -rf "$work/croi-esp"; cp -Rc "$built/esp-cpu-test" "$work/croi-esp" 2>/dev/null || cp -R "$built/esp-cpu-test" "$work/croi-esp"
mkdir -p "$work/out"                       # /mnt/term/root in Croi's sessions: files come out here to be compared
cat >"$work/sessions" <<EOF
#!/usr/bin/env bash
while IFS= read -r line; do
  timeout 60 "$croivx" cpu --key "$key" -k "$node" -r "$work/out" -c "\$line" "127.0.0.1!$port" </dev/null 2>&1 | tr -d '\r'
done <"\$1" >"\$2"
# Croi's poweroff command has its fs commit nothing: a sync does, and answers once it is on the disk.
timeout 60 "$croivx" cpu --key "$key" -k "$node" -c 'echo sync >/svc/fs/ctl && echo croi synced' "127.0.0.1!$port" </dev/null 2>&1 | tr -d '\r' >>"\$2"
timeout 60 "$croivx" cpu --key "$key" -k "$node" -c poweroff "127.0.0.1!$port" </dev/null >/dev/null 2>&1
exit 0
EOF
chmod +x "$work/sessions"
croi() {
  VX="$croivx" "$croi/tools/qemu.sh" --test "cpu: listening on" --forward "$port:17019" --disk "$disk" --timeout 300 --exits \
    --then "$work/sessions $work/$1.do $work/$1.out" "$arch" "$work/croi-esp" "$work/$1" "$edk2" >"$work/$1.log" 2>&1 ||
    { tail -20 "$work/$1.log"; cat "$work/$1.out" 2>/dev/null; fail "Croi's boot $1"; }
  grep -Fxq 'croi synced' "$work/$1.out" || { cat "$work/$1.out"; fail "Croi's boot $1: its sync"; }
  grep -aEq 'croi kernel: (powering off|PSCI SYSTEM_OFF)' "$work/$1/console.log" || { tail -20 "$work/$1/console.log"; fail "Croi's boot $1 did not power off"; }
}
# said FILE LINE...: the session printed each line, whole.
said() { local f="$work/$1.out" l; shift; for l in "$@"; do grep -Fxq -- "$l" "$f" || { cat "$f"; fail "no line \"$l\""; }; done; }
export ATHANOR_LINK_ROOT="$here/../tests/link-fixture" ATHANOR_NVME="samsung=$disk"
mounted='^fs: /dev/sdN0/taisce: mounted the volume$'
# athanor NAME COMMAND PATTERN...: boots the board's image, its session's output in NAME.out.
athanor() {
  local name="$1" command="$2"; shift 2
  ATHANOR_LINK_CMD="$command" ATHANOR_LINK_EXPECT="session over" ATHANOR_KEEP_LINK="$work/$name.out" ATHANOR_KEEP_LOG="$work/$name.console" \
    "$here/check-boot-uefi.sh" "$esp" "$edk2" 4 "$mounted" "^cpu: session ended" "$@" || { cat "$work/$name.out"; fail "Athanor's boot $name"; }
}
big=/bootfs/athanor/kernel.elf
sync='echo sync >/svc/fs/ctl; while(! ~ `{cat /svc/fs/status} *'"'sync done'"'*) sleep 1'
# whole FILE...: rc that says which files are the kernel's own bytes.
whole() { echo "for(f in $*) { s=\`{cksum $big}; t=\`{cksum /data/\$f}; if(~ \$s(1) \$t(1)) echo \$f is whole }"; }
# What Croi wrote, as either kernel reads it back.
theirs='cat /data/old/note /data/old/deep/moved; attr /data/old/note Croi:Mark; attr /data/Settings/Keyboard; ls /data/old'
kept=("from croi" "moved" "/data/old/note" "/data/old/big" "/data/old/deep")

# 1. Croi fills it.
cat >"$work/croi1.do" <<'EOF'
mkdir -p /data/old/deep /data/Settings /data/apps/pa/bin
echo from croi >/data/old/note; attr /data/old/note Croi:Mark true
cp /bin/launch-app /data/old/big; cp /data/old/big /mnt/term/root/big; cp /bin/launch-app /mnt/term/root/launch-app
echo gone >/data/old/gone; rm /data/old/gone; echo moved >/data/old/deep/was; mv /data/old/deep/was /data/old/deep/moved
>/data/Settings/Keyboard; attr /data/Settings/Keyboard Keyboard:RepeatDelay 700; attr /data/Settings/Keyboard Keyboard:Layout de
cp /bin/launch-app /data/apps/pa/bin/launch-app; attr /data/apps/pa/bin/launch-app Program:Executable true
{ echo service pa; echo program launch-app; echo app Persist App; echo mount /data fs/volume create } >/data/apps/pa/manifest
echo fs >/data/apps/pa/grants
mkdir -p /data/apps/pb/bin; cp /bin/swift-hello /data/apps/pb/bin/swift-hello; attr /data/apps/pb/bin/swift-hello Program:Executable true
{ echo service pb; echo program swift-hello; echo app Library App } >/data/apps/pb/manifest; echo install pb >/svc/launcher/ctl
echo install pa >/svc/launcher/ctl; echo start pa one >/svc/launcher/ctl; sleep 3; cat /data/pa.args
cat /data/old/note; attr /data/Settings/Keyboard; ls /data/old
EOF
croi croi1
said croi1 "from croi" "pa|one" "/data/old/note" "/data/old/big" "/data/old/deep"
cmp "$work/out/big" "$work/out/launch-app" && [ -s "$work/out/big" ] || fail "Croi's copy of a file differs"
sum="$(cksum "$work/out/big" | awk '{print $1, $2}') /data/old/big"          # as the guest's cksum prints it
settings="$(grep '^Keyboard:' "$work/croi1.out" | sort -u)"; [ "$(wc -l <<<"$settings")" -ge 2 ] || { cat "$work/croi1.out"; fail "Croi stored no settings"; }
IFS=$'\n' read -r -d '' -a settings < <(printf '%s\0' "$settings")
sound "Croi made and filled it"

# 2. Athanor finds it, writes, and is ended while it writes: once files are durable and two more have been written since.
# (It says so in a file of this machine's, over the session's /mnt/term.)
rm -f "$work/out/writing"
ATHANOR_LINK_ROOT="$work/out" ATHANOR_LINK_CMD="$theirs; cksum /data/old/big; /data/apps/pa/bin/launch-app; echo start pa two >/svc/launcher/ctl; echo start pb >/svc/launcher/ctl; sleep 3; cat /svc/launcher/status; echo from athanor >/data/new; for(i in 1 2) cat $big >/data/a.\$i; $sync; echo durable; while() for(i in 1 2 3) { cat $big >/data/b.\$i; if(~ \$i 2) echo b.2 >/mnt/term/root/writing }" \
  ATHANOR_LINK_EXPECT="never said" ATHANOR_KEEP_LINK="$work/athanor1.out" ATHANOR_KEEP_LOG="$work/athanor1.console" \
  "$here/check-boot-uefi.sh" "$esp" "$edk2" 4 "$mounted" >"$work/athanor1.log" 2>&1 &
boot=$!
while kill -0 $boot 2>/dev/null && ! [ -s "$work/out/writing" ]; do sleep 0.1; done
kill -0 $boot 2>/dev/null || { cat "$work/athanor1.out" "$work/athanor1.log"; fail "Athanor's first boot ended before it was writing"; }
kill $boot; wait $boot 2>/dev/null
said athanor1 "${kept[@]}" "$sum" "${settings[@]}" durable "pa rebuild needed: built for another system restarts 0 volume" \
  "pb rebuild needed: built for another system restarts 0 volume"
tr -d '\r' <"$work/athanor1.console" | grep -Fxq "athanor: launcher: pa was built for another system or an older one: build it again and install it again" ||
  fail "Athanor does not say why Croi's app doesn't start"
[ "$(outside)" = "$before" ] || fail "the disk was written outside the volume before Athanor was ended"
echo "ok: Athanor read all of it, and was ended while it wrote"

# 3. Athanor again, on what that left.
athanor athanor2 "$theirs; cksum /data/old/big $big; cat /data/new; $(whole a.1 a.2); rm /data/b.*; cat $big >/data/c.1; attr /data/Settings/Keyboard Keyboard:RepeatDelay 650; $sync; echo session over"
settings=("${settings[@]/700/650}")
said athanor2 "${kept[@]}" "$sum" "from athanor" "a.1 is whole" "a.2 is whole"
sound "Athanor was ended while it wrote, and wrote again"

# 4. Croi finds both kernels' files, starts its app, and writes.
cat >"$work/croi2.do" <<EOF
$theirs
cat /data/new; cp /data/old/big /mnt/term/root/old.big; for(f in a.1 a.2 c.1) cp /data/\$f /mnt/term/root/\$f; ls /data /data/crash
echo start pa three >/svc/launcher/ctl; sleep 3; cat /data/pa.args
echo croi again >/data/again; rm /data/a.1; cat /data/again
EOF
croi croi2
said croi2 "${kept[@]}" "${settings[@]}" "from athanor" "pa|three" "croi again"
cmp "$work/out/old.big" "$work/out/launch-app" || fail "Croi reads its own file differently after Athanor"
for f in a.1 a.2 c.1; do
  grep -Fxq "$(cksum "$work/out/$f" | awk '{print $1, $2}') $big" "$work/athanor2.out" || fail "Croi reads Athanor's $f differently"
done
sound "Croi found both kernels' files, ran its app, and wrote"

# 5. And Athanor once more.
athanor athanor3 "$theirs; cksum /data/old/big; cat /data/new /data/again; $(whole a.2 c.1); echo last >/data/last; $sync; echo session over"
said athanor3 "${kept[@]}" "$sum" "${settings[@]}" "from athanor" "croi again" "a.2 is whole" "c.1 is whole"
sound "Athanor found it as Croi left it"

# 6. The board's own run (volume-run(8)) writes its files, its machine ended as it does and booted until they are durable; Croi reads them; the next run
# of Athanor's finds and removes them, and Croi has the volume as it was.
rm -rf "$work/files"; "$here/volume-step.sh" "$esp" "$work/files" files || fail "volume-step.sh"
"$here/check-boot-uefi.sh" "$work/files" "$edk2" 4 "^volume-run: writing /data/volume-run/5$" >"$work/run0.log" 2>&1 || { cat "$work/run0.log"; fail "Athanor's run did not begin"; }
run() { # NAME PATTERN
  ATHANOR_EXPECT_EXIT=1 ATHANOR_KEEP_LOG="$work/$1.console" "$here/check-boot-uefi.sh" "$work/files" "$edk2" 4 "$2" "^volume-run: files: passed$" "^athanor: launcher: rebooting$" >"$work/$1.log" 2>&1 ||
    { cat "$work/$1.log"; fail "Athanor's run $1"; }
}
run run1 "^volume-run: files: durable; the next boot looks for them$"
sound "Athanor's own run, ended once as it wrote, wrote its files"
cat >"$work/croi3.do" <<EOF
$theirs
cat /data/new /data/again /data/last; ls /data/volume-run; cat /data/volume-run/last; echo; for(f in 1 2 3 4 5) cp /data/volume-run/\$f /mnt/term/root/run.\$f
EOF
croi croi3
said croi3 "${kept[@]}" "${settings[@]}" "from athanor" "croi again" "last" "/data/volume-run/complete"
i=0
for size in 1 4096 100001 1048576 6291456; do
  i=$((i + 1)); [ "$(wc -c <"$work/out/run.$i" | tr -d ' ')" = "$size" ] || fail "Croi reads file $i of Athanor's run at another size"
done
sound "Croi read what Athanor's own run wrote"
run run2 "^volume-run: files: all 5 are what an earlier boot wrote$"
printf '%s\n' "$theirs" 'cat /data/new /data/again /data/last; ls /data; echo croi done' >"$work/croi4.do"
croi croi4
said croi4 "${kept[@]}" "${settings[@]}" "from athanor" "croi again" "last" "croi done"
! grep -q volume-run "$work/croi4.out" || fail "the run's directory is still there"
sound "Croi has it as it was before that run"
echo "ok: one volume, Croi, Athanor ended while it wrote, Athanor, Croi, Athanor and Croi, and nothing was lost"
