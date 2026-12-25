#!/bin/bash
# brimstone-run.sh BRANCH [COMMAND...]
#
# Runs COMMAND (default: .build/debug/vx test --changed amd64 arm64) on
# brimstone with BRANCH checked out, in ~/Projects/OS/VectraOS, under the
# lock ~/vx-brimstone.lock: one run at a time there. Never touch that
# checkout without its lock.
#
# The lock is a directory holding an `owner` file (host, pid, start time,
# branch) and the run's `session`. A lock whose owner is a dead process on
# this host is stale: its run is ended and it is broken. Any other is
# waited on, for BRIM_WAIT_MIN minutes at most (default 60).
#
# The machine is shared: guarded.sh, copied there, starts nothing with less
# than BRIM_START_GB of memory available (16) and ends the run if less than
# BRIM_FLOOR_GB is left (6). Stopping this script stops the run there too.
#
# The command runs in zsh, under `zsh -lic`: over a plain ssh, swift is not on
# PATH and a stale .build/debug/vx runs instead. After the run the arch
# test logs are copied to build/vx/brimstone/, the checkout goes back to
# main and the lock is released.
#
# Temporary files go to the checkout's build/tmp, on disk. Never /tmp:
# there it is memory, and filling it takes the machine down.
#
# The last line is always `BRIM EXIT <status>`: the command's exit code,
# or one of push-failed, no-slot, no-workspace, low-disk, low-memory,
# stopped.
set -u
b=${1:?usage: brimstone-run.sh BRANCH [COMMAND...]}
shift
cmd=${*:-".build/debug/vx test --changed amd64 arm64"}

# The bare name `brimstone` may not resolve; mDNS does, with brimstone's
# own host key.
H=${BRIM_HOST:-brimstone.local}
ssh_=(ssh -o HostKeyAlias=brimstone -o BatchMode=yes -o ConnectTimeout=10 "$H")
export GIT_SSH_COMMAND="ssh -o HostKeyAlias=brimstone -o BatchMode=yes"
here=$(cd "$(dirname "$0")" && pwd)
wait_min=${BRIM_WAIT_MIN:-60}
me="$(hostname -s) $$ $(date -u +%FT%TZ) $b"
status=unknown
slot=Projects/OS/VectraOS
lock=vx-brimstone.lock

done_() { echo "BRIM EXIT $status"; }
trap done_ EXIT

git push -q -f "$H:$slot" "$b" || { status=push-failed; exit 2; }

# mkdir is atomic.
take() { "${ssh_[@]}" "mkdir ~/$lock 2>/dev/null && echo '$me' > ~/$lock/owner"; }
stale() { # 0 if the lock's owner is a dead process on this host
  local o host pid
  o=$("${ssh_[@]}" "cat ~/$lock/owner 2>/dev/null")
  read -r host pid _ <<<"$o"
  [[ $host == "$(hostname -s)" && $pid =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null
}
end_run() { # ends the session of the run that holds the lock
  "${ssh_[@]}" "s=\$(cat ~/$lock/session 2>/dev/null) && [ -n \"\$s\" ] && { pkill -TERM -s \$s; sleep 2; pkill -KILL -s \$s; }; true"
}
if ! "${ssh_[@]}" "test -e ~/$slot/.git"; then
  echo "brimstone-run: no checkout at ~/$slot on brimstone"
  status=no-workspace
  exit 4
fi
deadline=$((SECONDS + wait_min * 60))
until take; do
  if stale; then
    echo "brimstone-run: breaking a stale lock: $("${ssh_[@]}" "cat ~/$lock/owner 2>/dev/null")"
    # Its run may still be going there though its owner here is dead.
    end_run
    "${ssh_[@]}" "rm -rf ~/$lock"
    continue
  fi
  if ((SECONDS >= deadline)); then
    echo "brimstone-run: held for ${wait_min} min: $("${ssh_[@]}" "cat ~/$lock/owner 2>/dev/null")"
    status=no-slot
    exit 3
  fi
  sleep 60
done
echo "brimstone-run: $b, $(git rev-parse --short "$b")"

release() {
  end_run
  [[ -n ${st:-} ]] && rm -f "$st"
  mkdir -p build/vx/brimstone
  scp -q -o HostKeyAlias=brimstone -o BatchMode=yes \
    "$H:$slot/build/vx/*-test.log" build/vx/brimstone/ 2>/dev/null
  "${ssh_[@]}" "cd ~/$slot && git checkout -q main; rm -rf build/tmp ~/$lock"
  done_
}
trap release EXIT
# bash runs a trap only between commands: the run below is waited for with
# `wait`, which a signal ends at once.
trap 'status=stopped; exit 130' TERM INT HUP

free_gb=$("${ssh_[@]}" "df -Pk ~/$slot | awk 'NR==2 {print int(\$4/1048576)}'")
if [[ $free_gb =~ ^[0-9]+$ ]] && ((free_gb < ${BRIM_MIN_FREE_GB:-20})); then
  echo "brimstone-run: only ${free_gb} GB free on brimstone"
  status=low-disk
  exit 5
fi

# The command as a file, so that it can hold any quote. A vx that didn't
# build ends the run, instead of a stale one testing the branch.
"${ssh_[@]}" "mkdir -p $slot/build/tmp" &&
  scp -q -o HostKeyAlias=brimstone -o BatchMode=yes "$here/guarded.sh" "$H:$slot/build/tmp/" &&
  printf 'swift build --product vx 2>&1 | tail -1 || exit 1\n%s\n' "$cmd" | "${ssh_[@]}" "cat > $slot/build/tmp/command" ||
  { status=push-failed; exit 2; }
st=$(mktemp)
{
  "${ssh_[@]}" "zsh -lic 'cd ~/$slot && git checkout -q --detach $b && export TMPDIR=\$PWD/build/tmp BRIM_START_GB=${BRIM_START_GB:-16} BRIM_FLOOR_GB=${BRIM_FLOOR_GB:-6} && bash build/tmp/guarded.sh ~/$lock build/tmp/command'"
  echo $? > "$st"
} 2>&1 | grep -v zle &
wait $!
status=$(cat "$st")
[[ $status == 75 ]] && status=low-memory
[[ $status =~ ^[0-9]+$ ]] || exit 6
exit "$status"
