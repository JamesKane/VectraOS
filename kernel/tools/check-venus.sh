#!/usr/bin/env bash
# Boots a GPU image with QEMU's GL virtio GPU: loinnir-test, or compose-test, menutest (Deskbar's menu), gl-test, glmark2-test or vkmark-test (tier1.cmake) in an image of its own, draws through Venus on this machine's
# GPU and judges the pixels read back (of the last two, that Radharc showed their frames, and how they ended). Linux only: QEMU needs virtio-gpu-gl-pci with Venus, egl-headless and memfd memory (6 GiB).
# VK_DRIVER_FILES names the Vulkan driver QEMU renders on (any of the machine's without it).
#   check-venus.sh BUILD-DIR EDK2-DIR ARCH [loinnir-test | compose-test | menutest | gl-test | glmark2-test | vkmark-test]
# Its first line says which GPU and driver the test ran on. Exits 0 only if the test passed, 1 if not, 2 where this QEMU can't run it.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
build="$1"; edk2="$2"; arch="$3"; name="${4:-loinnir-test}"; on="$name: on "
# more: the lines a program says besides: its GPU, and its scene's result, whatever its rate. A benchmark writes a scene's line in two parts, the scene as it
# starts and `FPS: N FrameTime: T ms` as it ends, and another program's line may come between: each part is a pattern, anywhere in a line.
more=(); right=""; marks="its frames were shown, and closing its window ends it"
case "$name" in loinnir-test) image=venus ;; compose-test) image=compose ;; menutest) image=menu; on='menutest: on renderer gpu ' ;; gl-test) image=gl; on='gles: OpenGL ES over the core'"'"'s [a-z]* backend, on ' ;;
  glmark2-test) image=glmark2; right="$marks"; on='gles: OpenGL ES over the core'"'"'s [a-z]* backend, on '; more=('GL_RENDERER: +[^ ]' '\[build\] ' 'FPS: [1-9][0-9]* FrameTime: ') ;;
  vkmark-test) image=vkmark; right="$marks"; on='vulkan-core: the Vulkan layer over the core'"'"'s [a-z]* backend, on '; more=('Device Name: +[^ ]' '\[cube\] ' 'FPS: [1-9][0-9]* FrameTime: ') ;;
  *) echo "check-venus: no test $name"; exit 2 ;; esac
qemu=qemu-system-aarch64; [ "$arch" != amd64 ] || qemu=qemu-system-x86_64
devices="$("$qemu" -device help 2>/dev/null)"
case "$devices" in *'"virtio-gpu-gl-pci"'*) ;; *) echo "check-venus: no GPU: this $qemu has no virtio-gpu-gl-pci"; exit 2 ;; esac
export ATHANOR_ARCH="$arch" ATHANOR_GPU=venus ATHANOR_BOOT_SECONDS="${ATHANOR_BOOT_SECONDS:-300}" ATHANOR_KEEP_LOG="${ATHANOR_KEEP_LOG:-$build/$image.console.log}"
export ATHANOR_QEMU_ERR="${ATHANOR_QEMU_ERR:-$build/$image.qemu.log}"
rm -f "$ATHANOR_KEEP_LOG" "$ATHANOR_QEMU_ERR"
out="$("$here/check-boot-uefi.sh" "$build/esp-athanor-$image" "$edk2" 4 '^virtio-gpu: .*3D: capsets .*host-visible ' "^$on" \
  "^$name: passed \\([1-9][0-9]* checks\\)\$" "^athanor: launcher: $name ended with 0\$" ${more[@]+"${more[@]}"})"
status=$?
gpu="$(tr -d '\r' 2>/dev/null <"$ATHANOR_KEEP_LOG" | sed -n "s/^$on//p" | head -1)"
if [ "$status" = 0 ]; then verdict="${right:-the pixels read back are right}"; else verdict="FAILED"; fi
echo "check-venus: $name, $arch, on ${gpu:-no GPU} by ${VK_DRIVER_FILES:-any Vulkan driver of this machine}: $verdict"
printf '%s\n' "$out"
[ "$status" = 0 ] || { echo "check-venus: QEMU said:"; tail -5 "$ATHANOR_QEMU_ERR" 2>/dev/null; }
tr -d '\r' 2>/dev/null <"$ATHANOR_KEEP_LOG" | grep -a "$name: \|FPS: \|^gles: \|^virtio-gpu: " | tail -40
exit "$status"
