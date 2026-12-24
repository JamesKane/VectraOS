#!/usr/bin/env bash
# Boots an ESP holding the loader (its Athanor profile) and the Athanor kernel under QEMU virt (AArch64, tcg) with edk2, the way
# the board starts it (EL2, PSCI by smc, RAM above 4 GiB), and asserts the console has a line for every pattern. Written for this
# tree. Correctness only; nothing here is timed. The limit is a cap, not a measurement.
#   check-boot-uefi.sh [--bootfs FILE] [--rsdp] ESP-DIR EDK2-DIR CORES PATTERN...   (grep -E patterns; all must appear; `2x:` and `all:` below)
# --bootfs FILE adds the lines the kernel must print for that file: its size, first word and the sum of its 8-byte words as it read
# through the handoff (the file is what the ESP's bootfs.img was made from, or any file the kernel should not match).
# --rsdp also requires the RSDP address the loader printed to be the one the kernel reports from the handoff.
# Exits 0 when they all do. A control with a pattern that cannot appear must exit non-zero.
# QEMU is waited for as the script ends, so a boot that follows on the same disk (check-persist.sh) finds the disk's lock released.
# ATHANOR_REPLAY=LOG: judge a console log a boot kept, with no boot (what a control needs: check-controls.sh). ATHANOR_KEEP_LOG=FILE keeps this boot's log
# there; ATHANOR_KEEP_LINK=FILE its first cpu session's output; ATHANOR_RUN=DIR: no test but a machine for a person (run.sh): this process becomes QEMU, its files in DIR. ATHANOR_LOG=FILE has the console written to it from the start, for a script that answers the guest. ATHANOR_KEEP_BUILD=FILE: when the boot passed, the sum of its kernel and bootfs is written there, beside the log kept.
set -uo pipefail
bootfs=""; rsdp=""
while [ "${1:-}" = "--bootfs" ] || [ "${1:-}" = "--rsdp" ]; do
  if [ "$1" = "--bootfs" ]; then bootfs="$2"; shift 2; else rsdp=1; shift; fi
done
esp="$1"; edk2="$2"; cores="$3"; shift 3
limit="${ATHANOR_BOOT_SECONDS:-120}"
# The limit is wall-clock seconds from here, for every wait below (the subshells' too: they inherit SECONDS), so a boot that hangs ends by the
# script's own deadline, its console kept and its CPUs dumped, before a harness's timeout of the same length would kill it. A count of 0.1 s
# sleeps is not that: each pass also runs the pattern greps over a growing log, and a long boot's passes took several times their sleep.
deadline=$((SECONDS + limit))
in_time() { [ "$SECONDS" -lt "$deadline" ]; }
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"; log="${ATHANOR_LOG:-$work/console.log}"; qpid=""; replay="${ATHANOR_REPLAY:-}"
trap '[ -z "${ATHANOR_KEEP_LOG:-}" ] || cp "$log" "$ATHANOR_KEEP_LOG" 2>/dev/null; [ -z "${ATHANOR_KEEP_LINK:-}" ] || cp "$work/link.out" "$ATHANOR_KEEP_LINK" 2>/dev/null; [ -n "$qpid" ] && { kill "$qpid" 2>/dev/null; wait "$qpid" 2>/dev/null; }; [ -n "${ipid:-}" ] && kill "$ipid" 2>/dev/null; [ -n "${lpid:-}" ] && kill "$lpid" 2>/dev/null; kill $(jobs -p) 2>/dev/null; rm -rf "$work"' EXIT
if [ -n "${ATHANOR_RUN:-}" ]; then trap - EXIT; rm -rf "$work"; work="$ATHANOR_RUN"; log="$work/console.log"; fi
if [ -n "$replay" ]; then cp "$replay" "$log"; else
: >"$log"
[ -z "${ATHANOR_KEEP_BUILD:-}" ] || rm -f "$ATHANOR_KEEP_BUILD" "$ATHANOR_KEEP_LOG"
data="${ATHANOR_DISK:-$work/data.img}"
[ -e "$data" ] || truncate -s 16M "$data"
# ATHANOR_BOOT_IMAGE: a raw disk image the firmware boots from, in place of the ESP directory (the installer writes back to its stick);
# ATHANOR_BOOT_ADDR and ATHANOR_DISK_ADDR fix the PCI slots of the boot and data disks (a boot entry holds its disk's slot); ATHANOR_NO_DATA drops
# the data disk.
# A boot that fails should say what each thread waits on: the ESP is a copy, its command line with `athanor.watchdog=` the limit (watchdog(7)). The
# kernel counts from its first program's start, so its report comes after the limit here, and never in a boot that is only slow; a boot that fails is
# given the time for it (stuckreport below). Not for a command line that has the word, nor a boot from a disk image.
espdir="$esp"
if [ -z "${ATHANOR_BOOT_IMAGE:-}${ATHANOR_RUN:-}" ] && ! grep -q 'athanor\.watchdog=' "$esp/croi/cmdline"; then
  espdir="$work/esp-stuck"
  cp -Rc "$esp" "$espdir" 2>/dev/null || { rm -rf "$espdir"; cp -R "$esp" "$espdir"; }                      # -c: macOS's clones, no bytes copied
  printf 'athanor.watchdog=%s %s\n' "$limit" "$(tr -d '\n' <"$esp/croi/cmdline")" >"$espdir/croi/cmdline"
fi
espdrive="if=none,format=raw,file=fat:rw:$espdir,id=esp"; [ -z "${ATHANOR_BOOT_IMAGE:-}" ] || espdrive="if=none,format=raw,file=$ATHANOR_BOOT_IMAGE,id=esp"
# The virtio disks are modern and take the addresses of the IOMMU (the driver refuses one that does not: virtio-blk(3)).
modern=disable-legacy=on,iommu_platform=on
espdev="virtio-blk-pci,$modern,drive=esp${ATHANOR_BOOT_ADDR:+,addr=$ATHANOR_BOOT_ADDR}"
datadrive=(-drive "if=none,format=raw,file=$data,id=d0" -device "virtio-blk-pci,$modern,drive=d0${ATHANOR_DISK_ADDR:+,addr=$ATHANOR_DISK_ADDR}")
[ -z "${ATHANOR_NO_DATA:-}" ] || datadrive=()
# ATHANOR_DISK2: a second disk after the data disk (sdF2), for the tests that edit its partition table; ATHANOR_DISK2_OPTS: more of its -drive.
# Then it has no ioeventfd, with which QEMU ends the requests in it as its bus mastering goes off, as no real device has to.
extra=(); [ -z "${ATHANOR_DISK2:-}" ] || extra=(-drive "if=none,format=raw,file=$ATHANOR_DISK2,id=d1${ATHANOR_DISK2_OPTS:+,$ATHANOR_DISK2_OPTS}" -device "virtio-blk-pci,$modern,drive=d1${ATHANOR_DISK2_OPTS:+,ioeventfd=off}${ATHANOR_DISK2_ADDR:+,addr=$ATHANOR_DISK2_ADDR}")
# The QEMU devices the probes and services drive (edu, virtio input and the console link); ATHANOR_NO_VIRTIO=1 leaves them out with the data
# disk, and boots from an NVMe disk, as the board does: every probe and service of a virtio or edu device must then say it skips.
first=(-device edu); [ "${ATHANOR_ARCH:-arm64}" = "amd64" ] || first+=(-device ramfb)
# ATHANOR_USB_INPUT=1 leaves out virtio's input: QEMU gives a key to one keyboard, the last a driver started, and that would be virtio's.
devices=(); [ -n "${ATHANOR_USB_INPUT:-}" ] || devices=(-device virtio-keyboard-pci,id=kbd0 -device virtio-mouse-pci,id=mouse0 -device virtio-tablet-pci,id=tab0)
# ATHANOR_NO_LINK=1 leaves out the serial device the cpu link runs over, as a board has none.
[ -n "${ATHANOR_NO_LINK:-}" ] || devices+=(-chardev "socket,id=link,path=$work/link.sock,server=on,wait=off" -device virtio-serial-pci,id=vser0 -device virtconsole,chardev=link)
# ATHANOR_NETDEV: a QEMU -netdev with the id net0, and a virtio network card on it (check-net.sh); without it there is no network.
[ -z "${ATHANOR_NETDEV:-}" ] || devices+=(-netdev "$ATHANOR_NETDEV" -device virtio-net-pci,netdev=net0,disable-legacy=on,iommu_platform=on,romfile=)
# ATHANOR_SOUND=virtio or hda: a sound device with an output and an input, on a backend that is silent and keeps the device's time.
case "${ATHANOR_SOUND:-}" in
  virtio) devices+=(-audiodev none,id=snd0 -device virtio-sound-pci,audiodev=snd0,disable-legacy=on,iommu_platform=on) ;;
  hda) devices+=(-audiodev none,id=snd0 -device ich9-intel-hda -device hda-duplex,audiodev=snd0) ;;
esac
# ATHANOR_SD and ATHANOR_EMMC: a raw image (its size a power of two) as an SD card or an eMMC, each in an SD host controller of its own (check-driver.sh).
[ -z "${ATHANOR_SD:-}" ] || devices+=(-drive "if=none,format=raw,file=$ATHANOR_SD,id=sd0" -device sdhci-pci,sd-spec-version=3 -device sd-card,drive=sd0)
[ -z "${ATHANOR_EMMC:-}" ] || devices+=(-drive "if=none,format=raw,file=$ATHANOR_EMMC,id=emmc0" -device sdhci-pci,sd-spec-version=3 -device emmc,drive=emmc0)
# ATHANOR_GPU=2d: a virtio GPU of two outputs, one enabled at 1024x768, beside the boot's framebuffer. venus: one whose contexts QEMU renders on
# this machine's GPU (check-venus.sh); its blobs are the guest's to map, so the guest's memory is a file both have.
# ATHANOR_MEMORY: the machine's memory, 6G if not said. The kernel's layout has 8 MiB of it; its contiguous pool is 1/32 of the rest, a power of two.
display=none; memory=(); ram="${ATHANOR_MEMORY:-6G}"
case "${ATHANOR_GPU:-}" in
  venus) devices+=(-device virtio-gpu-gl-pci,id=gpu0,iommu_platform=on,disable-legacy=on,blob=on,venus=on,hostmem=1G)
         display=egl-headless; memory=(-object memory-backend-memfd,id=mem,size=$ram,share=on -machine memory-backend=mem) ;;
  2d) devices+=(-device virtio-gpu-pci,id=gpu0,iommu_platform=on,disable-legacy=on,max_outputs=2,edid=on,xres=1024,yres=768) ;;
esac
# ATHANOR_USB=1: a USB controller (xHCI) with a hub on its port 4. ATHANOR_USB_STICK: a raw image, as a USB stick on it (`stick`), and ATHANOR_USB_LOCKED
# one as the write-protected drive `stickro`, which nothing holds until a program asks (`qemu: device_add usb-storage,bus=usb.0,drive=stickro,...`):
# both are nodes of their own, so a stick pulled out can be put back. ATHANOR_USB_INPUT=1: a mouse on the hub and a
# keyboard on a USB 2 controller (EHCI) of its own, and no other.
if [ -n "${ATHANOR_USB:-}" ]; then
  devices+=(-device qemu-xhci,id=usb -device usb-hub,bus=usb.0,port=4)
  [ -z "${ATHANOR_USB_STICK:-}" ] || devices+=(-blockdev "driver=raw,node-name=stick,file.driver=file,file.filename=$ATHANOR_USB_STICK" -device usb-storage,bus=usb.0,drive=stick,id=stick)
  [ -z "${ATHANOR_USB_LOCKED:-}" ] || devices+=(-blockdev "driver=raw,node-name=stickro,read-only=on,file.driver=file,file.read-only=on,file.filename=$ATHANOR_USB_LOCKED")
  [ -z "${ATHANOR_USB_INPUT:-}" ] || devices+=(-device usb-mouse,bus=usb.0,port=4.1 -device usb-ehci,id=usb2 -device usb-kbd,bus=usb2.0,port=1)
fi
# ATHANOR_MMIO_RNG=1 (arm64): virtio's entropy device in the first virtio-mmio slot, which ACPI names: a platform device with DMA.
[ -z "${ATHANOR_MMIO_RNG:-}" ] || devices+=(-global virtio-mmio.force-legacy=false -device virtio-rng-device,bus=virtio-mmio-bus.0)
if [ -n "${ATHANOR_NO_VIRTIO:-}" ]; then
  espdev="nvme,drive=esp,serial=athanor-esp"; datadrive=(); extra=(); devices=(); first=(); [ "${ATHANOR_ARCH:-arm64}" = "amd64" ] || first=(-device ramfb)
fi
# ATHANOR_NVME: NVMe disks, as SERIAL=FILE words, after the others. The driver writes none but one of serial athanor-scratch, and that one only
# in the scratch variant's build (nvme(3)).
n=0
for spec in ${ATHANOR_NVME:-}; do
  extra+=(-drive "if=none,format=raw,file=${spec#*=},id=nvme$n" -device "nvme,drive=nvme$n,serial=${spec%%=*}"); n=$((n + 1))
done
outside=(-display "$display" -monitor none -serial "file:$log")
[ -z "${ATHANOR_RUN:-}" ] || outside=(${ATHANOR_DISPLAY:+-display "$ATHANOR_DISPLAY"} -serial mon:stdio)
# ATHANOR_SCREEN=1920x1080: the framebuffer's size, which only amd64's VGA lets the firmware be told (arm64's is 800x600).
[ -z "${ATHANOR_SCREEN:-}" ] || [ "${ATHANOR_ARCH:-arm64}" != "amd64" ] || extra+=(-device "VGA,xres=${ATHANOR_SCREEN%x*},yres=${ATHANOR_SCREEN#*x}")
if [ "${ATHANOR_ARCH:-arm64}" = "amd64" ]; then
  vars="${ATHANOR_VARS:-$work/vars.raw}"; [ -e "$vars" ] || cp "$edk2/ovmf/OVMF_VARS.fd" "$vars"
  qemu=(qemu-system-x86_64 -machine q35 -accel tcg -cpu "${ATHANOR_CPU:-max}" -smp "$cores" -m "$ram" ${memory[@]+"${memory[@]}"} \
    "${outside[@]}" -qmp "unix:$work/qmp.sock,server=on,wait=off" -qmp "unix:$work/diag.sock,server=on,wait=off" ${ATHANOR_REBOOTS:--no-reboot} \
    -drive "if=pflash,format=raw,readonly=on,file=$edk2/ovmf/OVMF_CODE.fd" -drive "if=pflash,format=raw,file=$vars" \
    -drive "$espdrive" -device "$espdev" ${first[@]+"${first[@]}"} ${datadrive[@]+"${datadrive[@]}"} ${extra[@]+"${extra[@]}"} ${devices[@]+"${devices[@]}"})
else
  vars="${ATHANOR_VARS:-$work/vars.raw}"; [ -e "$vars" ] || cp "$edk2/aarch64/vars-template-pflash.raw" "$vars"
  # Its firmware waits five seconds for a key before it boots, unless it is told how long.
  qemu=(qemu-system-aarch64 -machine virt,acpi=on,gic-version=3,virtualization=on -accel tcg -cpu "${ATHANOR_CPU:-max}" -smp "$cores" -m "$ram" ${memory[@]+"${memory[@]}"} -boot menu=on,splash-time=0 \
    "${outside[@]}" -qmp "unix:$work/qmp.sock,server=on,wait=off" -qmp "unix:$work/diag.sock,server=on,wait=off" ${ATHANOR_REBOOTS:--no-reboot} \
    -drive "if=pflash,format=raw,readonly=on,file=$edk2/aarch64/QEMU_EFI-pflash.raw" -drive "if=pflash,format=raw,file=$vars" \
    -drive "$espdrive" -device "$espdev" ${first[@]+"${first[@]}"} ${datadrive[@]+"${datadrive[@]}"} ${extra[@]+"${extra[@]}"} ${devices[@]+"${devices[@]}"})
fi
[ -z "${ATHANOR_RUN:-}" ] || exec "${qemu[@]}"
"${qemu[@]}" >/dev/null 2>"${ATHANOR_QEMU_ERR:-/dev/null}" &
qpid=$!
# Input for inputprobe: once it says it is ready, the host presses and releases "a" on the keyboard and moves and clicks the tablet's pointer, through QMP
# (events are queued by the device either way; nothing here is timed).
# (ATHANOR_INPUT_TWICE=1: the guest boots again in the same QEMU, a warm boot: its inputprobe is answered too.)
inject() {
  local want="${1:-1}"
  while in_time && [ "$(tr -d '\r' <"$log" | grep -c "^athanor: inputprobe: ready$")" -lt "$want" ]; do
    # An image without the probes starts at the launcher.
    [ "$want" != 1 ] || ! tr -d '\r' <"$log" | grep -q "^athanor: launcher: starting " || return
    sleep 0.1
  done
  [ -S "$work/qmp.sock" ] || return
  {
    echo '{"execute":"qmp_capabilities"}'; sleep 1
    echo '{"execute":"input-send-event","arguments":{"events":[{"type":"key","data":{"down":true,"key":{"type":"qcode","data":"a"}}}]}}'
    echo '{"execute":"input-send-event","arguments":{"events":[{"type":"key","data":{"down":false,"key":{"type":"qcode","data":"a"}}}]}}'
    echo '{"execute":"input-send-event","arguments":{"events":[{"type":"abs","data":{"axis":"x","value":12000}},{"type":"abs","data":{"axis":"y","value":20000}},{"type":"btn","data":{"down":true,"button":"left"}}]}}'
    sleep 2
  } | nc -U "$work/qmp.sock" >/dev/null 2>&1
}
# The cpu link (cpu(8)): once the guest says it is ready, a cpu session runs from the host over the console's socket: `vx cpu --socket` with a command
# (ATHANOR_LINK_CMD) and a directory for /mnt/term (ATHANOR_LINK_ROOT); its output is kept in link.out and must hold ATHANOR_LINK_EXPECT (and
# ATHANOR_LINK_ALSO and ATHANOR_LINK_ALSO2, if set).
# ATHANOR_LINK_HOLDIN=1: the first session's input is a pipe that stays open and says nothing (a read of dev/cons waits).
# ATHANOR_LINK_ENDS=1: the command ends the guest (reboot, poweroff), so the session's exit status is not judged. The session ends when the guest says how rc ended, so nothing here is timed.
linkpump() {
  while in_time && ! { tr -d '\r' <"$log" | grep -q "^cpu: ready on /dev/serial0$"; }; do sleep 0.1; done
  # ATHANOR_LINK_AFTER: and once the console has a line matching it.
  [ -z "${ATHANOR_LINK_AFTER:-}" ] || while in_time && [ "$(tr -d '\r' <"$log" | grep -Ec -- "$ATHANOR_LINK_AFTER")" -lt 1 ]; do sleep 0.1; done
  [ -S "$work/link.sock" ] || return
  [ -n "${ATHANOR_LINK_CMD:-}" ] || [ -n "${ATHANOR_LINK_VXUPDATE:-}" ] || return
  if [ -n "${ATHANOR_LINK_VXUPDATE:-}" ]; then
    # shellcheck disable=SC2086
    "${ATHANOR_VX:?}" update --socket "$work/link.sock" $ATHANOR_LINK_VXUPDATE >"$work/link.out" 2>"$work/link.err" </dev/null
  elif [ -n "${ATHANOR_LINK_HOLDIN:-}" ]; then
    # The terminal's input stays open and silent, so a read of its dev/cons waits for as long as the session lasts. ATHANOR_LINK_RELEASE_ON:
    # once the console has a line matching it (grep -E), the input gets ATHANOR_LINK_RELEASE_LINE and ends (a state the guest reached, not a time).
    mkfifo "$work/hold"; exec 8<>"$work/hold"
    if [ -n "${ATHANOR_LINK_RELEASE_ON:-}" ]; then
      "${ATHANOR_VX:?}" cpu --socket "$work/link.sock" -r "${ATHANOR_LINK_ROOT:-/}" -c "$ATHANOR_LINK_CMD" >"$work/link.out" 2>"$work/link.err" <"$work/hold" 8>&- &
      local fpid=$!
      while in_time && ! { tr -d '\r' <"$log" | grep -Eq -- "$ATHANOR_LINK_RELEASE_ON"; }; do sleep 0.1; done
      printf '%s\n' "${ATHANOR_LINK_RELEASE_LINE:-}" >&8
      exec 8>&-
      wait "$fpid"
    else
      "${ATHANOR_VX:?}" cpu --socket "$work/link.sock" -r "${ATHANOR_LINK_ROOT:-/}" -c "$ATHANOR_LINK_CMD" >"$work/link.out" 2>"$work/link.err" <"$work/hold"
    fi
  else
    "${ATHANOR_VX:?}" cpu --socket "$work/link.sock" -r "${ATHANOR_LINK_ROOT:-/}" -c "$ATHANOR_LINK_CMD" >"$work/link.out" 2>"$work/link.err" </dev/null
  fi
  echo "$?" >"$work/link.first"
  # A second session, interactive: rc prompts and reads its lines from this terminal's input (ATHANOR_LINK_INPUT).
  if [ -n "${ATHANOR_LINK_INPUT:-}" ]; then
    if [ -n "${ATHANOR_LINK_SIGINT_ON:-}" ]; then
      # ^C: the first line is sent, and once the session's output holds the pattern (the command is under way) the host presses ^C (SIGINT to
      # `vx cpu`, the note `interrupt`); then the second line (ATHANOR_LINK_INPUT2) is sent, and the input ends. Nothing here is timed.
      mkfifo "$work/in2"; exec 9<>"$work/in2"
      "${ATHANOR_VX:?}" cpu --socket "$work/link.sock" -r "${ATHANOR_LINK_ROOT:-/}" >"$work/link2.out" 2>"$work/link2.err" <"$work/in2" 9>&- &
      local cpid=$!
      printf '%s\n' "$ATHANOR_LINK_INPUT" >&9
      while in_time && ! grep -qF "$ATHANOR_LINK_SIGINT_ON" "$work/link2.out" 2>/dev/null; do sleep 0.1; done
      kill -INT "$cpid" 2>/dev/null
      printf '%s\n' "${ATHANOR_LINK_INPUT2:-}" >&9
      exec 9>&-
      wait "$cpid"
      echo "$?" >"$work/link2.done"
    else
      printf '%s\n' "$ATHANOR_LINK_INPUT" | "${ATHANOR_VX:?}" cpu --socket "$work/link.sock" -r "${ATHANOR_LINK_ROOT:-/}" >"$work/link2.out" 2>"$work/link2.err"
      echo "$?" >"$work/link2.done"
    fi
  fi
  echo done >"$work/link.done"
}
linkpump &
lpid=$!
# The `qemu:` lines a program prints on the console are commands for the host (the desktop-test presses keys and moves the pointer this way): each is
# turned into QMP events as it appears. Nothing here is timed: a command is sent when its line has been read, in order.
pump() {
  local sock="$work/qmp.sock"
  [ -z "${ATHANOR_NO_INPUT:-}" ] || return                                                   # ATHANOR_NO_INPUT: nobody at the keys, as at a board
  while in_time && ! { tr -d '\r' <"$log" | grep -q "^radharc: [0-9]*x[0-9]* on \|^qemu: "; }; do sleep 0.1; done
  [ -S "$sock" ] || return
  mkfifo "$work/q"
  nc -U "$sock" <"$work/q" >/dev/null 2>&1 &
  exec 7>"$work/q"
  echo '{"execute":"qmp_capabilities"}' >&7
  local seen=0 total line cmd arg key held x y
  while true; do
    total=$(tr -d '\r' <"$log" | grep -c "^qemu: ")
    while [ "$seen" -lt "$total" ]; do
      seen=$((seen + 1))
      line=$(tr -d '\r' <"$log" | grep "^qemu: " | sed -n "${seen}p")
      set -- ${line#qemu: }
      cmd="$1"; shift
      case "$cmd" in
        # `sendkey a ctrl-c`: each word pressed and released; one of several keys, joined by `-`, is held in that order and released in the other.
        sendkey) for arg in "$@"; do
            held=""
            for key in ${arg//-/ }; do
              held="$key $held"
              echo "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":true,\"key\":{\"type\":\"qcode\",\"data\":\"$key\"}}}]}}" >&7
            done
            for key in $held; do
              echo "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":false,\"key\":{\"type\":\"qcode\",\"data\":\"$key\"}}}]}}" >&7
            done
          done ;;
        keydown) echo "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":true,\"key\":{\"type\":\"qcode\",\"data\":\"$1\"}}}]}}" >&7 ;;
        keyup) echo "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":false,\"key\":{\"type\":\"qcode\",\"data\":\"$1\"}}}]}}" >&7 ;;
        mouse_move) x="$1"; y="$2"
          echo "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"rel\",\"data\":{\"axis\":\"x\",\"value\":$x}},{\"type\":\"rel\",\"data\":{\"axis\":\"y\",\"value\":$y}}]}}" >&7 ;;
        mouse_button) if [ "$1" = 1 ]; then arg=true; else arg=false; fi
          echo "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"btn\",\"data\":{\"down\":$arg,\"button\":\"left\"}}]}}" >&7 ;;
        # `mouse_right down` or `up`: the secondary button; `mouse_wheel up` or `down`: one notch of the wheel.
        mouse_right) if [ "$1" = down ]; then arg=true; else arg=false; fi
          echo "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"btn\",\"data\":{\"down\":$arg,\"button\":\"right\"}}]}}" >&7 ;;
        # `device_add DRIVER,PROPERTY=VALUE,...` and `device_del ID`: a device plugged in, and pulled out.
        device_add) arg="\"driver\":\"${1%%,*}\""
          for key in $(echo "${1#*,}" | tr , " "); do arg="$arg,\"${key%%=*}\":\"${key#*=}\""; done
          echo "{\"execute\":\"device_add\",\"arguments\":{$arg}}" >&7 ;;
        device_del) echo "{\"execute\":\"device_del\",\"arguments\":{\"id\":\"$1\"}}" >&7 ;;
        mouse_wheel) b="wheel-$1"
          echo "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"btn\",\"data\":{\"down\":true,\"button\":\"$b\"}}]}}" >&7
          echo "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"btn\",\"data\":{\"down\":false,\"button\":\"$b\"}}]}}" >&7 ;;
      esac
      sleep 0.03   # events reach the guest one at a time: the pointer's button and its moves come from different devices
    done
    sleep 0.05
  done
}
# ATHANOR_TYPE: what a person at the keyboard types, over QEMU's other QMP socket: `PATTERN=>KEY ...` a line, each typed once the console has a line
# matching its pattern (`2x:` as below), in order. A key is QEMU's name for it; @FILE.ppm
# takes the screen as it is then.
typist() {
  local sock="$work/diag.sock" pattern keys key n
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    pattern="${line%%=>*}"; keys="${line#*=>}"; n=1
    case "$pattern" in 2x:*) n=2; pattern="${pattern#2x:}" ;; esac
    while in_time && [ "$(tr -d '\r' <"$log" | grep -Ec -- "$pattern")" -lt "$n" ]; do sleep 0.1; done
    { echo '{"execute":"qmp_capabilities"}'; sleep 0.5
      for key in $keys; do
        case "$key" in
          @*) echo "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"${key#@}\"}}"; sleep 0.5; continue ;;
        esac
        echo "{\"execute\":\"send-key\",\"arguments\":{\"keys\":[{\"type\":\"qcode\",\"data\":\"$key\"}]}}"; sleep 0.2
      done; sleep 0.5; } | nc -U "$sock" >/dev/null 2>&1 &
    local np=$!
    # macOS's nc doesn't end with its input: it is ended once the keys are out.
    ( sleep $((3 + $(wc -w <<<"$keys") / 4)); kill "$np" 2>/dev/null ) >/dev/null 2>&1
    wait "$np" 2>/dev/null
  done <<<"$1"
}
[ -z "${ATHANOR_TYPE:-}" ] || typist "$ATHANOR_TYPE" &
( inject; [ -z "${ATHANOR_INPUT_TWICE:-}" ] || inject 2; pump ) &
ipid=$!
fi
if [ -n "$bootfs" ]; then
  size=$(wc -c <"$bootfs" | tr -d ' ')
  head=$(od -An -tx4 -N4 "$bootfs" | tr -d ' ')
  sum=0; for w in $(od -An -v -tx8 "$bootfs"); do sum=$(( sum + 0x$w )); done   # 64-bit, wrapping, as the kernel adds
  sum=$(printf '%016x' "$sum")
  set -- "$@" "^athanor: bootfs $size bytes at 0x[0-9a-f]+ \(in the table\), head 0x0*$head, sum of its words 0x$sum\$"
fi
# A pattern starting `2x:` must appear twice (a boot that came again in the same QEMU, as a warm boot's does). One starting `all:` must appear in a
# line whose every number is CORES (`threads ran on 4 of 4 cores` with four cores: N of N, and N the cores QEMU was given).
every_number_is_cores() { local l x ok; while IFS= read -r l; do ok=1; for x in $(printf '%s\n' "$l" | grep -Eo '[0-9]+'); do [ "$x" = "$cores" ] || ok=0; done; [ "$ok" = 1 ] && return 0; done; return 1; }
all_found() {
  local p n
  for p in "$@"; do
    n=1
    case "$p" in
      2x:*) n=2; p="${p#2x:}" ;;
      all:*) tr -d '\r' <"$log" | grep -E -- "${p#all:}" | every_number_is_cores || return 1; continue ;;
    esac
    [ "$(tr -d '\r' <"$log" | grep -Ec -- "$p")" -ge "$n" ] || return 1
  done
}
begun=0; began=""                                   # the kernel's first program: how many times it has started, and when it last did
while in_time; do
  n=$(tr -d '\r' <"$log" | grep -ac '^athanor: userboot: athanor/userboot is '); [ "$n" = "$begun" ] || { begun="$n"; began="$SECONDS"; }
  if all_found "$@"; then
    if [ -n "$rsdp" ]; then
      l=$(tr -d '\r' <"$log" | sed -n 's/^acpi: RSDP 0x\([0-9a-f]*\),.*/\1/p' | head -1)
      k=$(tr -d '\r' <"$log" | sed -n 's/^athanor: ACPI RSDP at 0x\([0-9a-f]*\)$/\1/p' | head -1)
      [ -n "$l" ] && [ -n "$k" ] && [ $((0x$l)) -ne 0 ] && [ $((0x$l)) -eq $((0x$k)) ] || { echo "FAIL: the RSDP the loader printed (${l:-none}) is not the kernel's (${k:-none})"; exit 1; }
    fi
    # ATHANOR_EXPECT_EXIT=1: the guest asked firmware to reset or power off, and QEMU (-no-reboot) must have ended by itself.
    if [ -n "${ATHANOR_EXPECT_EXIT:-}" ]; then
      while kill -0 "$qpid" 2>/dev/null && in_time; do sleep 0.1; done
      kill -0 "$qpid" 2>/dev/null && { echo "FAIL: the guest asked firmware to reset, and QEMU is still running"; exit 1; }
    fi
    if [ -n "${ATHANOR_LINK_EXPECT:-}" ]; then
      while [ ! -f "$work/link.done" ] && in_time; do sleep 0.1; done
      { [ "$(cat "$work/link.first" 2>/dev/null)" = 0 ] || [ -n "${ATHANOR_LINK_ENDS:-}" ]; } && grep -qF "$ATHANOR_LINK_EXPECT" "$work/link.out" 2>/dev/null || { echo "FAIL: the cpu session over the console link did not run: $(cat "$work/link.err" 2>/dev/null | head -2) out: $(head -c 3000 "$work/link.out" 2>/dev/null)"; tr -d "\r" <"$log" | grep -E "^(cpu|(virtio-blk|nvme|fs|fatfs|update|athanor: launcher)):" | tail -20; exit 1; }
      [ -z "${ATHANOR_LINK_ALSO:-}" ] || grep -qF "$ATHANOR_LINK_ALSO" "$work/link.out" 2>/dev/null || { echo "FAIL: the cpu session's output lacks '$ATHANOR_LINK_ALSO': $(head -c 1500 "$work/link.out" | tr '\n' '|')"; exit 1; }
      [ -z "${ATHANOR_LINK_ALSO2:-}" ] || grep -qF "$ATHANOR_LINK_ALSO2" "$work/link.out" 2>/dev/null || { echo "FAIL: the cpu session's output lacks '$ATHANOR_LINK_ALSO2': $(head -c 1500 "$work/link.out" | tr '\n' '|')"; exit 1; }
      if [ -n "${ATHANOR_LINK_INPUT:-}" ]; then
        [ "$(cat "$work/link2.done" 2>/dev/null)" = 0 ] && grep -qF "${ATHANOR_LINK_EXPECT2:?}" "$work/link2.out" 2>/dev/null || { echo "FAIL: the interactive cpu session did not run: $(head -c 3000 "$work/link2.err" 2>/dev/null) out: $(head -c 1500 "$work/link2.out" 2>/dev/null)"; exit 1; }
        [ -z "${ATHANOR_LINK_NOT:-}" ] || ! grep -qF "$ATHANOR_LINK_NOT" "$work/link2.out" 2>/dev/null || { echo "FAIL: the interactive cpu session printed '$ATHANOR_LINK_NOT': $(head -c 1500 "$work/link2.out")"; exit 1; }
      fi
    fi
    # A probe or service whose device is absent says `<name>: skipped, no <device>` and ends cleanly; on QEMU every device is there, so such a
    # line fails the boot unless ATHANOR_NO_VIRTIO left the devices out. An NVMe disk never fails it: one is attached only by the novirtio boot.
    skips() { tr -d '\r' <"$log" | grep -E "^athanor: [a-z0-9-]+: skipped, no " | grep -Ev ": skipped, no nvme$"; }
    if [ -z "${ATHANOR_NO_VIRTIO:-}" ] && skips >/dev/null; then
      echo "FAIL: a device QEMU has was not found: $(skips | head -3 | tr '\n' '|')"; exit 1
    fi
    tr -d '\r' <"$log" | grep -E "^athanor: desktop-test: " | tail -2
    # ATHANOR_CALL_STATUSES=TABLE: what the boot's calls returned is held against the table (check-call-statuses.sh, with abi.h beside it).
    if [ -n "${ATHANOR_CALL_STATUSES:-}" ]; then
      "$here/check-call-statuses.sh" "$log" "$ATHANOR_CALL_STATUSES" "$here/../kernel/include/athanor/abi.h" || exit 1
    fi
    # Which build the log kept is of, for who judges it later (check-controls.sh).
    [ -z "${ATHANOR_KEEP_BUILD:-}" ] || cat "$esp/croi/kernel.elf" "$esp/croi/bootfs.img" | cksum >"$ATHANOR_KEEP_BUILD"
    echo "ok: $*"; exit 0
  fi
  kill -0 "$qpid" 2>/dev/null || break
  sleep 0.1
done
[ -f "$work/link.err" ] && { echo "link out: $(head -c 30000 "$work/link.out" 2>/dev/null | tr "\n" "|")"; echo "link err: $(head -c 30000 "$work/link.err" | tr "\n" "|")"; }
# A check that failed is said first: its program ends without the line waited for, which alone reads as a boot that ran out of time.
tr -d '\r' <"$log" | grep -aE '(^|: )FAILED: |checks? passed, [0-9]+ FAILED' | head -20 | sed 's/^/FAILED CHECK: /'
echo "FAIL: not every pattern appeared in ${limit}s; missing (none listed: they came as the limit passed):"
for p in "$@"; do
  case "$p" in
    all:*) tr -d '\r' <"$log" | grep -E -- "${p#all:}" | every_number_is_cores || echo "  $p (every number $cores): $(tr -d '\r' <"$log" | grep -E -- "${p#all:}" | head -1)" ;;
    2x:*) c=$(tr -d '\r' <"$log" | grep -Ec -- "${p#2x:}"); [ "$c" -ge 2 ] || echo "  $p (seen $c times)" ;;
    *) [ "$(tr -d '\r' <"$log" | grep -Ec -- "$p")" -ge 1 ] || echo "  $p" ;;        # counted: `grep -q` ends the pipe early, a failure under pipefail
  esac
done
[ -z "$qpid" ] || kill -0 "$qpid" 2>/dev/null || echo "  (QEMU had exited)"
# Where every CPU is, for a boot that went silent: QEMU is asked over its own QMP socket (diag.sock, which the input pump never holds) for every
# CPU's registers, and each CPU's PC, LR, SP and level are added to the kept log, the kernel's addresses symbolized (`kernel.elf` beside the ESP's
# bootfs, llvm-symbolizer on PATH or ATHANOR_SYMBOLIZER). Every step has an end: macOS `nc -U` does not exit when its input does, so it is killed
# after 5 s, whether QEMU answered or not.
unmoved() { case "$1" in ''|*[!0-9a-fA-F]*) echo "0x$1" ;; *) printf '0x%x\n' $((0x$1 - moved)) ;; esac; }        # an address, as the symbols have it (cpudump's `moved`)
cpudump() {
  local sock="$work/diag.sock" raw="$work/cpus.raw" np kp
  [ -n "$qpid" ] && kill -0 "$qpid" 2>/dev/null && [ -S "$sock" ] || { echo "cpus: QEMU is not running"; return; }
  { echo '{"execute":"qmp_capabilities"}'; sleep 0.5
    echo '{"execute":"human-monitor-command","arguments":{"command-line":"info registers -a"}}'; sleep 3; } | nc -U "$sock" >"$raw" 2>/dev/null &
  np=$!
  ( sleep 5; kill "$np" 2>/dev/null ) &
  kp=$!
  wait "$np" 2>/dev/null; kill "$kp" 2>/dev/null; wait "$kp" 2>/dev/null
  grep -q '"return": *"[^"]*CPU#' "$raw" 2>/dev/null || { echo "cpus: QEMU did not answer"; return; }
  local sym="${ATHANOR_SYMBOLIZER:-$(command -v llvm-symbolizer 2>/dev/null)}" elf="$esp/croi/kernel.elf"
  # The answer is one JSON string: its \r\n become lines. arm64: PC, X30, SP (the level's own) and PSTATE (DAIF in bits 6-9) with its level;
  # amd64: RIP, RSP, RFLAGS (IF is bit 9) and the CPL.
  sed -n 's/.*"return": *"\(.*CPU#.*\)".*/\1/p' "$raw" | sed 's/\\r\\n/\n/g; s/\\n/\n/g' | tr -d '\r' | awk '
    function out() { if (cpu != "") print cpu, "pc=" pc, "lr=" lr, "sp=" sp, "pstate=" ps, el }
    /^CPU#/ { out(); cpu = $1; pc = lr = sp = ps = el = "?"; next }
    { for (i = 1; i <= NF; i++) {
        if ($i ~ /^PC=/) pc = substr($i, 4); else if ($i ~ /^X30=/) lr = substr($i, 5); else if ($i ~ /^SP=/) sp = substr($i, 4)
        else if ($i ~ /^PSTATE=/) ps = substr($i, 8); else if ($i ~ /^EL[0-3][th]$/) el = $i
        else if ($i ~ /^RIP=/) pc = substr($i, 5); else if ($i ~ /^RSP=/) sp = substr($i, 5); else if ($i ~ /^RFL=/) ps = substr($i, 5)
        else if ($i ~ /^CPL=/) el = $i
      } }
    END { out() }' >"$work/cpus.txt"
  echo "cpus (QEMU, as the boot timed out):"
  local c pc lr rest where moved=0 place
  # The kernel says where it is and where its symbols have it (`athanor: kernel at A, linked at B`): the last one, after a warm boot.
  place="$(tr -d '\r' <"$log" | LC_ALL=C sed -nE 's/^athanor: kernel at (0x[0-9a-f]+), linked at (0x[0-9a-f]+)$/\1 - \2/p' | tail -1)"
  [ -z "$place" ] || moved=$((place))
  while read -r c pc lr rest; do
    where=""
    case "$rest" in *EL0*|*CPL=3*) where=" | a program (EL0)";; esac
    if [ -z "$where" ] && [ -n "$sym" ] && [ -f "$elf" ] && [ "${pc#pc=}" != "?" ]; then
      where=" | $("$sym" --obj="$elf" --functions=linkage --no-inlines "$(unmoved "${pc#pc=}")" "$(unmoved "${lr#lr=}")" 2>/dev/null | awk 'NF { n++; if (n % 2) f = $0; else { sub(/.*\//, "", $0); printf "%s%s (%s)", s, f, $0; s = " <- " } }' | cut -c1-400)"
    fi
    echo "  $c $pc $lr $rest$where"
  done <"$work/cpus.txt"
}
# The kernel's stuck report, due the limit's time after its first program started: waited for, but no longer than a quarter of the limit more.
stuckreport() {
  [ -n "$began" ] && grep -q 'athanor\.watchdog=' "$espdir/croi/cmdline" && kill -0 "$qpid" 2>/dev/null || return
  local end=$((began + limit + 3)) most=$((deadline + (limit > 40 ? limit / 4 : 10))) head='^athanor: stuck: the system has not ended'
  [ "$end" -le "$most" ] || { echo "stuck report: not waited for: the kernel had run for $((SECONDS - began))s of its ${limit}s"; return; }
  while [ "$SECONDS" -lt "$end" ] && kill -0 "$qpid" 2>/dev/null && ! grep -aq "$head" "$log"; do sleep 0.5; done
  grep -aq "$head" "$log" && sleep 1 && echo "stuck report: in the console log, $(grep -ac '^athanor: stuck: thread ' "$log") threads" || echo "stuck report: none came"
}
[ -n "$replay" ] || { cpudump | tee "$work/cpus.out"; stuckreport; }
[ -n "$replay" ] || { kept="$PWD/athanor-failed-$$.console.log"; cp "$log" "$kept" 2>/dev/null && cat "$work/cpus.out" >>"$kept" 2>/dev/null; echo "console log kept: $kept"; }
echo "console tail:"; tr -d '\r' <"$log" | tail -"${ATHANOR_TAIL:-12}"; exit 1
