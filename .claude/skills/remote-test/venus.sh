#!/bin/bash
# venus.sh ARCH TEST...        (on brimstone, through brimstone-run.sh)
#
# kernel/tools/check-venus.sh for each TEST, on its image, which this builds.
# The tests of tier 1 (gl-test, glmark2-test, vkmark-test) need a tree
# configured with it. Exits 0 only if every test passed.
set -u
arch=${1:?usage: venus.sh ARCH TEST...}
shift
[[ $# -gt 0 ]] || set -- loinnir-test compose-test menutest
# The AMD iGPU's: the other GPU drives the machine's desktop.
export VK_DRIVER_FILES=${VK_DRIVER_FILES:-/usr/share/vulkan/icd.d/radeon_icd.x86_64.json}
# The machine is shared: a slow boot there says nothing.
export ATHANOR_BOOT_SECONDS=600
[[ -f $VK_DRIVER_FILES ]] || { echo "venus: no driver at $VK_DRIVER_FILES"; exit 2; }
out=$PWD/build/venus
mkdir -p "$out"
git log --oneline -1
cmake --preset "$arch" > "$out/configure.log" 2>&1 || { echo "venus: configure failed"; tail -5 "$out/configure.log"; exit 1; }
failed=0
for t; do
  case $t in
    loinnir-test) image=venus ;;
    menutest) image=menu ;;
    *) image=${t%-test} ;;
  esac
  if ! nice ninja -j $(($(nproc) / 2)) -C "build/$arch" "athanor-$image-esp" > "$out/$t-build.log" 2>&1; then
    echo "venus: $t: its image wasn't built"
    grep -m6 -E 'error:|FAILED' "$out/$t-build.log" | cut -c1-240
    failed=1
    continue
  fi
  kernel/tools/check-venus.sh "build/$arch" /usr/share/edk2 "$arch" "$t" > "$out/$t.log" 2>&1
  r=$?
  head -1 "$out/$t.log" | cut -c1-240
  ((r == 0)) || { echo "venus: $t: exit $r"; tail -20 "$out/$t.log" | cut -c1-200; failed=1; }
done
exit "$failed"
