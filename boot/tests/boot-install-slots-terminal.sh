#!/usr/bin/env bash
# boot-install-slots's terminal (update(8), D204): run by qemu.sh --then once the installed
# system's cpu server listens, one phase of one boot. The disk holds four builds' worth of
# system in turn (their bootfs have `build N` in lib/update/marker); each phase says what the
# node must be and does what that boot is for:
#
#   boot-install-slots-terminal.sh PHASE VX PORT WORK BUILD LOADER KERNEL
#
#   first   build 1 in slot a, no record. Refusals (no loader, nothing to commit or go back
#           to), then build 2 into slot b as a trial of one start; cancelled by `--rollback`,
#           and staged again.
#   second  build 2, in slot b, the trial the loader started. The launcher commits it when the
#           boot comes up; the old system is the spare; `--rollback` goes back to it.
#   third   build 1 again, slot a (the rollback). Build 3, which commits only by hand, into slot b.
#   fourth  build 3 on trial. It is left alone, an update over it is refused, and `--commit`
#           commits it. Then build 4, which never commits, into slot a.
#   fifth   build 4 on trial, never committed.
#   sixth   build 3 again: the trial of build 4 ran out of starts, and the loader went back.
#
# The host reads the disk after each boot.

set -euo pipefail
phase=$1 vx=$2 port=$3 work=$4 build=$5 loader=$6 kernel=$7
here=$(cd "$(dirname "$0")" && pwd)
tests=$here/../../services/cpu/tests
key=$tests/terminal.key
node=${QEMU_LINE##*key }
node=${node:0:64}
[[ $node =~ ^[0-9a-f]{64}$ ]] || { echo "boot-install-slots: no node key in: $QEMU_LINE" >&2; exit 1; }
[[ $node == "$(cat "$tests/node.pub")" ]] || { echo "boot-install-slots: the node's key isn't its image's: $QEMU_LINE" >&2; exit 1; }
at="127.0.0.1!$port"
out=$work/$phase

fail() {
  echo "boot-install-slots: $phase: $1" >&2
  [[ -f ${2:-} ]] && { echo "--- what vx showed:" >&2; cat "$2" >&2; }
  exit 1
}
call() { timeout 60 "$vx" cpu --key "$key" -k "$node" -c "$1" "$at" < /dev/null 2>&1 | tr -d '\r'; }
# vx update ARGS...: the output in $out.update, and its status.
vxupdate() { timeout 250 "$vx" update --key "$key" -k "$node" "$@" "$at" > "$out.update" 2>&1; }
# stage N TRIES [extra args]: build N put in the slot that isn't running, on trial.
stage() {
  local n=$1 tries=$2
  shift 2
  vxupdate --loader "$loader" --kernel "$kernel" --bootfs "$build/bootfs-install-payload$n.img" --cmdline "$build/cmdline-install-payload$n" \
    --tries "$tries" "$@"
}
# slots: the node's record, as `update --slots` says it (key=value words).
slots() { call 'update --slots' | sed -n 's/^update: slots: //p'; }
want_slots() { # WHAT WORDS
  local got
  got=$(slots)
  [[ $got == "$2" ]] || fail "$1: the record is '$got', not '$2'"
}
marker() { [[ $(call 'cat /lib/update/marker') == "build $1" ]] || fail "the node isn't build $1: $(call 'cat /lib/update/marker')"; }
refused() { # WHAT TEXT: the command in $out.update was refused, with TEXT
  grep -q "$2" "$out.update" || fail "$1: not refused with '$2'" "$out.update"
}

case $phase in
first)
  marker 1
  want_slots "an ESP with no record" "none: this ESP holds one system, in slot a"
  call 'update --commit' > "$out.update" || true
  refused "commit with no record" "no slot record"
  call 'update --rollback' > "$out.update" || true
  refused "rollback with no record" "no slot record"
  # A first slot is made with the loader that reads it.
  if timeout 250 "$vx" update --key "$key" -k "$node" --kernel "$kernel" --bootfs "$build/bootfs-install-payload2.img" \
    --cmdline "$build/cmdline-install-payload2" "$at" > "$out.update" 2>&1; then fail "a first slot was written without its loader" "$out.update"; fi
  refused "a first slot without a loader" "give loader="
  want_slots "after the refusal" "none: this ESP holds one system, in slot a"
  # Some of a slot's files are not a slot.
  if timeout 60 "$vx" update --key "$key" -k "$node" --bootfs "$build/bootfs-install-payload2.img" "$at" > "$out.update" 2>&1; then
    fail "a slot of one file was written" "$out.update"
  fi
  refused "one file" "a slot holds a whole system"
  stage 2 1 || fail "vx update refused build 2" "$out.update"
  grep -q '^update: passed: slot b written' "$out.update" || fail "the slot update didn't pass" "$out.update"
  grep -q 'on trial' "$out.update" || fail "the update doesn't say the system is on trial" "$out.update"
  want_slots "build 2 staged" "running=a active=b good=a state=trial tries=1 spare=no"
  # The running system can't vouch for a trial it isn't.
  call 'update --commit' > "$out.update" || true
  refused "commit of a staged trial" "staged and not started"
  # Cancelled, and staged again over the slot it wrote.
  call 'update --rollback' > "$out.update"
  grep -q 'the staged trial is cancelled' "$out.update" || fail "rollback didn't cancel the staged trial" "$out.update"
  want_slots "cancelled" "running=a active=a good=a state=committed tries=0 spare=no"
  call 'update --rollback' > "$out.update" || true
  refused "a second rollback" "no earlier system"
  stage 2 1 || fail "vx update refused build 2 again" "$out.update"
  want_slots "build 2 staged again" "running=a active=b good=a state=trial tries=1 spare=no"
  echo "boot-install-slots: first: refusals, then build 2 in slot b on trial (one start), cancelled and staged again"
  ;;
second)
  marker 2
  # The launcher commits when every service is up: the record says so once it has.
  for _ in $(seq 60); do
    [[ $(slots) == *"state=committed"* ]] && break
    sleep 1
  done
  want_slots "build 2 came up" "running=b active=b good=b state=committed tries=0 spare=yes"
  call 'update --rollback' > "$out.update"
  grep -q 'the next boot starts slot a, the system before the last update' "$out.update" || fail "rollback didn't switch to the spare" "$out.update"
  want_slots "rolled back" "running=b active=a good=a state=committed tries=0 spare=yes"
  echo "boot-install-slots: second: build 2 started on trial, was committed by the boot, and rolled back by hand to slot a"
  ;;
third)
  marker 1
  want_slots "after the rollback" "running=a active=a good=a state=committed tries=0 spare=yes"
  stage 3 1 || fail "vx update refused build 3" "$out.update"
  want_slots "build 3 staged" "running=a active=b good=a state=trial tries=1 spare=no"
  echo "boot-install-slots: third: back on build 1 in slot a; build 3 (which commits by hand) staged in slot b"
  ;;
fourth)
  marker 3
  want_slots "build 3 on trial" "running=b active=b good=a state=trial tries=0 spare=no"
  # An update would overwrite the good system.
  if stage 4 1; then fail "an update over an uncommitted trial" "$out.update"; fi
  refused "an update over a running trial" "isn't committed"
  call 'update --commit' > "$out.update"
  grep -q 'slot b committed' "$out.update" || fail "commit by hand didn't pass" "$out.update"
  want_slots "build 3 committed by hand" "running=b active=b good=b state=committed tries=0 spare=yes"
  # Build 4 never commits: the next trial is its own.
  stage 4 1 || fail "vx update refused build 4" "$out.update"
  want_slots "build 4 staged" "running=b active=a good=b state=trial tries=1 spare=no"
  echo "boot-install-slots: fourth: build 3 stayed on trial until update --commit; build 4 staged in slot a"
  ;;
fifth)
  marker 4
  want_slots "build 4 on trial" "running=a active=a good=b state=trial tries=0 spare=no"
  echo "boot-install-slots: fifth: build 4 started on trial; nothing commits it"
  ;;
sixth)
  marker 3
  want_slots "after the fall back" "running=b active=b good=b state=failed tries=0 spare=no"
  call 'update --rollback' > "$out.update" || true
  refused "a rollback to a failed trial" "no earlier system"
  echo "boot-install-slots: sixth: the trial of build 4 ran out of starts: build 3 in slot b again, and nothing to go back to"
  ;;
*) fail "no phase $phase" ;;
esac
