#!/bin/bash
# full-suite.sh [-R REGEX] [ARCH...]        (on brimstone, through brimstone-run.sh)
#
# The boot tests of each ARCH (default arm64, then amd64), one arch at a
# time, builds included, then the man, test and loc checks. The machine is
# shared: a boot that is slow there says nothing, so each has 600 s in place
# of its own limit. The repository's limits are for a quiet machine.
# -R: only the tests whose names match, and no checks.
set -u
only='^athanor' checks=yes
if [[ ${1:-} == -R ]]; then only=$2; checks=no; shift 2; fi
[[ $# -gt 0 ]] || set -- arm64 amd64
out=$PWD/build/suite
rm -rf "$out"
mkdir -p "$out"
jobs=$(($(nproc) / 2)) failed=0
git log --oneline -1

suite() { # ARCH
  local a=$1 file r
  cmake --preset "$a" > "$out/$a-configure.log" 2>&1 || { echo "$a: configure failed"; tail -5 "$out/$a-configure.log"; return 1; }
  if ! nice cmake --build "build/$a" -j "$jobs" > "$out/$a-build.log" 2>&1; then
    echo "$a: build failed"
    grep -m6 -nE 'error:|FAILED' "$out/$a-build.log" | cut -c1-240
    return 1
  fi
  file=build/$a/kernel/CTestTestfile.cmake
  grep -q athanor-uefi-boot-persist "$file" || { echo "$a: no boot tests configured in $file"; return 1; }
  mkdir -p "$out/$a"
  sed -E 's/ATHANOR_BOOT_SECONDS=[0-9]+/ATHANOR_BOOT_SECONDS=600/g' "$file" > "$out/$a/CTestTestfile.cmake"
  ctest --test-dir "$out/$a" -j 2 --timeout 1500 --no-tests=error --output-on-failure -R "$only" > "$out/$a-test.log" 2>&1
  r=$?
  mkdir -p build/vx
  cp "$out/$a-test.log" "build/vx/$a-test.log"
  grep -E 'Test +#.*sec' "$out/$a-test.log" | grep -v Passed | cut -c1-110
  echo "$a: $(grep 'tests passed' "$out/$a-test.log" || echo "ctest exit $r")"
  return "$r"
}
for a; do suite "$a" || failed=1; done
if [[ $checks == yes ]]; then
  for c in man test loc; do
    .build/debug/vx "$c" --check > "$out/$c.log" 2>&1 || { echo "$c check failed:"; tail -5 "$out/$c.log"; failed=1; }
  done
fi
exit "$failed"
