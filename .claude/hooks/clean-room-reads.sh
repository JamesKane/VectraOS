#!/bin/bash
# PreToolUse hook on Read, Grep, Glob and Bash: the clean-room rule.
# Only GPL source is off limits to work in this tree (the owner,
# 2026-12-01); permissive source may be read directly, its licence
# checked (chinese-wall/README.md, "Before asking the wall"). This refuses
# any tool call that names
#   ../linux*, ../drm-* (or the same under Projects/OS/): GPL trees;
#   the AbyssBSD workspace's Linux, drm and vendor driver trees (linux-6.13,
#   radxa-kernel, drm-*, the AIPU, VPU and NPU drivers, fastrpc, libdrm):
#   GPL or mixed, so shut whole (its freebsd-src, AbyssBSD and
#   AbyssBSD-Rust stay readable, licence checked);
#   chinese-wall/provenance (the dirty room's audit trail);
#   a .c or .h file in a session scratchpad (third-party source has been
#   found there before);
# and a Read of a file under ../mesa whose head names the GPL or LGPL, or
# names no licence at all (Mesa is MIT but for a few files). Searching Mesa
# with Grep or Bash is let through: open what it finds with Read, so its
# licence is checked.
# The dirty-room agents (dirty-room-answerer, dirty-room-reviewer) are
# let through: they are the only readers of GPL sources. The agent's
# type comes from the hook input's agent_type; a harness that doesn't
# send it gets the refusal, so dirty-room work then runs from a session
# opened in chinese-wall, not here.
input=$(cat)
agent=
tool=
path=
if command -v jq >/dev/null 2>&1; then
  agent=$(jq -r '.agent_type // empty' <<<"$input")
  tool=$(jq -r '.tool_name // empty' <<<"$input")
  path=$(jq -r '.tool_input.file_path // empty' <<<"$input")
  text=$(jq -c '.tool_input // {}' <<<"$input")
else
  [[ $input =~ \"agent_type\":\ *\"([^\"]*)\" ]] && agent=${BASH_REMATCH[1]}
  [[ $input =~ \"tool_name\":\ *\"([^\"]*)\" ]] && tool=${BASH_REMATCH[1]}
  [[ $input =~ \"file_path\":\ *\"([^\"]*)\" ]] && path=${BASH_REMATCH[1]}
  text=$input
fi
case $agent in dirty-room-answerer|dirty-room-reviewer) exit 0 ;; esac

# Arm China's NPU user-mode driver (Compass_NPU_Driver's Linux/driver/umd)
# is Apache-2.0, with an MIT ELF reader; the clean room may read it file by
# file to write our loader (the owner, 2026-12-03). Only Read (each file's
# head checked: no GPL, and a permissive licence named) and Glob reach it;
# armchina_aipu.h (a link into the GPL kmd/), include/simulator/ and
# 3rdparty/ (no SPDX tags; the dirty room, 2026-12-03) stay shut, as do a
# file whose real path leaves umd/ and everything else in the repository.
umd='AbyssBSD-workspace/Compass_NPU_Driver[A-Za-z0-9_.-]*/Linux/driver/umd/'
umddir='AbyssBSD-workspace/Compass_NPU_Driver[A-Za-z0-9_.-]*/Linux/driver/umd([/"]|$)'
if [[ $tool == Glob && $text =~ $umddir && ! $text =~ \.\. ]]; then
  exit 0
fi
if [[ $tool == Read && $path =~ $umd && ! $path =~ \.\. ]]; then
  if [[ $path =~ (armchina_aipu\.h$|/include/simulator/|/3rdparty/) ]]; then
    echo "clean-room: $path is GPL or carries no licence; don't read it. Ask the dirty room." >&2
    exit 2
  fi
  if [[ -e $path ]]; then
    real=$(cd "$(dirname -- "$path")" 2>/dev/null && pwd -P)/$(basename -- "$path")
    [[ -L $path ]] && real=$(cd "$(dirname -- "$path")" && cd "$(dirname -- "$(readlink -- "$path")")" 2>/dev/null && pwd -P)/$(basename -- "$(readlink -- "$path")")
    if [[ ! $real =~ $umd || $real =~ (/include/simulator/|/3rdparty/) ]]; then
      echo "clean-room: $path leads outside the readable part of the NPU's user-mode driver; don't read it." >&2
      exit 2
    fi
  fi
  if [[ -f $path ]]; then
    head=$(head -n 40 -- "$path")
    if grep -qiE 'GPL|General Public License' <<<"$head"; then
      echo "clean-room: $path names the GPL in its licence; don't read it." >&2
      exit 2
    fi
    if ! grep -qiE 'Apache|SPDX-License-Identifier: *(MIT|BSD|Apache)|Permission is hereby granted|\bMIT\b' <<<"$head"; then
      echo "clean-room: $path names no permissive licence in its first 40 lines; don't read it." >&2
      exit 2
    fi
  fi
  exit 0
fi

e='([/"'"'"' =:]|$)'
dirty=(
  "(^|[^A-Za-z0-9_.-])(\.\./)+(linux[A-Za-z0-9_.-]*|drm-[A-Za-z0-9_.-]*)$e"
  "/Projects/OS/(linux[A-Za-z0-9_.-]*|drm-[A-Za-z0-9_.-]*)$e"
  "AbyssBSD-workspace/(linux[A-Za-z0-9_.-]*|drm-[A-Za-z0-9_.-]*|radxa-kernel|aipu-kmod[A-Za-z0-9_.-]*|cix-vpu-driver|vpu-kmod|Compass_NPU_Driver[A-Za-z0-9_.-]*|fastrpc|libdrm)$e"
  "chinese-wall/provenance"
  "/scratchpad/[^\"' ]*\.[ch]$e"
)
for re in "${dirty[@]}"; do
  if [[ $text =~ $re ]]; then
    echo "clean-room: this names ${BASH_REMATCH[0]}, which is GPL source, on the dirty side of the wall." >&2
    echo "Read permissive sources directly (chinese-wall/README.md); for what needs GPL source, ask the dirty room (a dirty-room-answerer, or the chinese-wall session's inbox)." >&2
    exit 2
  fi
done

if [[ $tool == Read && $path =~ (^|/)mesa/ && -f $path ]]; then
  head=$(head -n 40 -- "$path")
  if grep -qiE 'GPL|General Public License' <<<"$head"; then
    echo "clean-room: $path names the GPL or LGPL in its licence; don't read it. Ask the dirty room for what it holds." >&2
    exit 2
  fi
  if ! grep -qiE 'SPDX-License-Identifier|Permission is hereby granted|MIT|BSD|Apache|Copyright' <<<"$head"; then
    echo "clean-room: $path has no licence in its first 40 lines; treat it as GPL and don't read it." >&2
    exit 2
  fi
fi
exit 0
