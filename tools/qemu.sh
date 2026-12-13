#!/usr/bin/env bash
# Boot a croi EFI system partition under QEMU with edk2 firmware.
#
#   qemu.sh [--test <text>] [--exits] [--then <command>] [--forward <host>:<guest>]... [--relay <guest>:<host>]... [--bridge <bridge>] [--disk <file>] [--nvme <file>] [--sd <file>] [--emmc <file>] [--usb] [--usb-storage <file>] [--keep] [--timeout <seconds>] [--registers-on <text>] [--iommu intel|amd] [--aia] [--no-acpi] <amd64|arm64|rv64> <esp-dir> <work-dir> <edk2-dir> [qemu args...]
#
# The ESP directory is served as a virtual FAT drive. Writable firmware
# variable stores are copied into <work-dir> on first use. With --test the
# run is headless and console output is copied to stdout and to
# <work-dir>/console.log (vx trace collect reads the traces in it); it
# succeeds as soon as a line containing <text> appears and fails after a
# timeout. With
# --exits (test mode only) the run goes on after that line until QEMU exits
# by itself (a guest power-off, or a reset: test runs pass -no-reboot), and
# fails if it doesn't within the timeout. On Linux, a test-mode QEMU that
# has printed nothing 10 s before its timeout has its host threads' states and
# stacks written to <work-dir>/qemu-stall.txt, and shown when the run fails.
# With --registers-on (test mode only), the first line containing that text
# prints every CPU's PC and frame-pointer backtrace (vx qemu-monitor): where
# each CPU is when a lockup is reported. Alternatives are separated by '|'.
# --iommu picks amd64's IOMMU (default intel; QEMU takes one at a time),
# or on rv64 `base` for an IOMMU without MSI_FLAT. --aia (rv64): the APLIC and
# IMSICs instead of the PLIC (K12i).
# --no-acpi (rv64): the firmware installs only QEMU's devicetree, as the
# Orange Pi RV2's U-Boot does, and the loader makes the ACPI tables from it
# (D51).
# In test mode the guest may type: a console line holding `qemu: sendkey
# KEYS` sends each of KEYS (QEMU's key names, separated by spaces) through
# the monitor's sendkey, to the keyboard the guest's driver last activated
# (V2 7d: launch-test's key through virtio-input); one holding `qemu:
# keydown KEY` presses KEY and one holding `qemu: keyup KEY` releases it
# (QMP's input-send-event, for key repeat); one holding `qemu:
# mouse_move DX DY` or `qemu: mouse_button N` runs that command, for the
# pointer (D83); one holding `qemu: device_add ARGS` adds that device, the
# way a USB keyboard is plugged in.
# With --then (test mode only), once the line is seen the command runs on
# the host, the line in $QEMU_LINE and the monitor's socket in $QEMU_MONITOR
# (for `vx qemu-monitor`), while the console goes on being copied;
# the run succeeds if the command does (boot-cpu: vx cpu into the guest).
# Every boot has a virtio-blk disk (D105, D106) at slot 0x13, through the
# IOMMU: <work-dir>/disk.img, or --disk's <file>, made first with
# `vx disk FILE 256M taisce:* --man REPO` (a Taisce volume, sparse, with
# this tree's manual at lib/man) if it isn't there; with
# --test and no --disk, made anew each run.
# --nvme adds <file> as an NVMe disk at slot 0x16, through the IOMMU, made
# as the virtio disk is if it isn't there, and with --test made anew each
# run, so a test never mounts a volume an older format made (boot-board).
# --sd adds <file> as an SD card in a version 3 SD host (sdhci-pci) at slot
# 0x18, made by vx disk with a taisce partition, 64 MiB (QEMU takes only a
# power of two), as --nvme makes its disk (boot-sdhci).
# --emmc adds <file> as an eMMC in another such host at slot 0x19, made
# the same way (boot-sdhci). QEMU puts each on the first host with a free
# bus: the card is given first, so it is 0x18's.
# --usb adds an xHCI controller (id usb) at slot 0x17, through the IOMMU,
# with a hub on its port 1 and a mouse on the hub's port 1 (boot-board);
# the hub's port 2 is free for a keyboard the guest asks for.
# --usb-storage adds <file> as a USB stick (usb-storage, id stick) on the
# xHCI controller, made by vx disk with a taisce partition, 64 MiB, as --nvme
# makes its disk (boot-usb-storage); a write protected one, a copy of it as
# stick.ro.img in the work directory, is declared as block node stickro,
# to plug in. The guest plugs and pulls devices out by printing `qemu:
# device_add ARGS` and `qemu: device_del ID`.
# --keep (test mode) keeps the --nvme, --sd, --emmc and --usb-storage files as
# they are, made by the caller, where a test otherwise makes them anew (boot-install: another
# system's disk, the installer's stick, and the same disks across its boots).
# --forward connects TCP port <host> on 127.0.0.1 to the guest's port
# <guest> (vx boot --cpu, boot-cpu); it may be given more than once.
# --relay is the other way: the guest's calls to 10.0.2.100!<guest> reach
# TCP port <host> on 127.0.0.1, a call each, relayed by bash (D153's
# boot-swarm-unlock: a node asking another guest's forwarded port).
# --bridge puts the virtio-net on <bridge> instead of QEMU's user network,
# through QEMU's bridge helper (/etc/qemu/bridge.conf must allow it): the
# guest is a host on that network, its address from the network's DHCP
# (D149: a node on the LAN beside the board); --forward is ignored then.
# --reboot lets the guest reset itself and go on, as a machine does: its RAM
# keeps what it held, which boot-crash needs to see a panic's record at the
# next boot (test runs otherwise pass -no-reboot, which ends QEMU at a reset).
# A kernel panic resets the machine (its default): without --reboot, a test
# run that prints `croi kernel: PANIC` fails there, before the line or
# after it, so the reset that ends QEMU is never taken for a clean exit.
# --timeout ends QEMU after <seconds> in test mode (90 by default; boot-cpu,
# which copies a bootfs over the link to warm-boot, needs more).

set -euo pipefail

# vx runs the monitor commands; CMake builds it (.build/debug/vx).
vx="${VX:-$(cd "$(dirname "$0")/.." && pwd)/.build/debug/vx}"

expect=
limit=90
exits=
registers_on=
iommu=intel
aia=
acpi=on
then=
forwards=() relays=()
bridge=
noreboot=(-no-reboot)
rebooting=
panicked=0
datadisk=
nvmedisk=
sddisk=
emmcdisk=
usb=
stickdisk=
keep=
while [[ ${1:-} == --* ]]; do
  case $1 in
    --test) expect=${2:?--test needs the text to wait for}; shift 2 ;;
    --exits) exits=1; shift ;;
    --registers-on) registers_on=${2:?--registers-on needs the text to wait for}; shift 2 ;;
    --iommu) iommu=${2:?--iommu needs intel or amd}; shift 2 ;;
    --aia) aia=1; shift ;;
    --no-acpi) acpi=off; shift ;;
    --then) then=${2:?--then needs a command}; shift 2 ;;
    --forward) forwards+=("${2:?--forward needs host:guest}"); shift 2 ;;
    --relay) relays+=("${2:?--relay needs guest:host}"); shift 2 ;;
    --bridge) bridge=${2:?--bridge needs a bridge}; shift 2 ;;
    --disk) datadisk=${2:?--disk needs a file}; shift 2 ;;
    --nvme) nvmedisk=${2:?--nvme needs a file}; shift 2 ;;
    --sd) sddisk=${2:?--sd needs a file}; shift 2 ;;
    --emmc) emmcdisk=${2:?--emmc needs a file}; shift 2 ;;
    --usb) usb=1; shift ;;
    --usb-storage) stickdisk=${2:?--usb-storage needs a file}; shift 2 ;;
    --keep) keep=1; shift ;;
    --reboot) noreboot=(); rebooting=1; shift ;;
    --timeout) limit=${2:?--timeout needs seconds}; shift 2 ;;
    *) echo "qemu.sh: unknown option $1" >&2; exit 2 ;;
  esac
done
if (( $# < 4 )); then
  sed -n '4p' "$0" >&2
  exit 2
fi
arch=$1 esp=$2 work=$3 edk2=$4
shift 4

mkdir -p "$work"

# Copy a firmware vars template into the work dir once, padded if needed.
vars() {
  local src=$1 dst=$work/$2 size=${3:-}
  if [[ ! -f $dst ]]; then
    cp "$src" "$dst"
    [[ -n $size ]] && truncate -s "$size" "$dst"
  fi
  echo "$dst"
}

disk=(-drive "if=none,format=raw,file=fat:rw:$esp,id=esp" -device virtio-blk-pci,drive=esp)

case $arch in
  amd64)
    # edu (00:10.0): a PCI device with MSI (K9d) and DMA for the boot
    # tests, behind QEMU's VT-d (K12a) or AMD-Vi (K12b), which must come
    # before the other devices.
    # VT-d with interrupt remapping (K12f) under TCG; KVM refuses it unless
    # the irqchip is split (the IOAPIC in QEMU), which would change every
    # interrupt timing the bench records, so KVM boots keep it off.
    intremap=on
    [[ " $* " == *" kvm "* ]] && intremap=off
    case $iommu in
      intel) iommu_device=intel-iommu,intremap=$intremap; [[ $intremap == on ]] && iommu_device+=,eim=on ;;
      amd) iommu_device=amd-iommu,intremap=$intremap,dma-remap=on ;;
      amd-xt) iommu_device=amd-iommu,intremap=on,xtsup=on,dma-remap=on ;;
      *) echo "qemu.sh: --iommu takes intel, amd or amd-xt" >&2; exit 2 ;;
    esac
    qemu=(qemu-system-x86_64 -machine q35 -cpu max -device "$iommu_device" -device edu,addr=0x10
          -drive "if=pflash,format=raw,readonly=on,file=$edk2/ovmf/OVMF_CODE.fd"
          -drive "if=pflash,format=raw,file=$(vars "$edk2/ovmf/OVMF_VARS.fd" amd64-vars.fd)")
    ;;
  arm64)
    # ramfb gives the firmware a linear GOP framebuffer.
    # edu: DMA through the SMMUv3 for the IOMMU boot test (K12c).
    qemu=(qemu-system-aarch64 -machine virt,acpi=on,iommu=smmuv3,gic-version=3 -cpu max -device ramfb
          -device edu,addr=0x10
          -drive "if=pflash,format=raw,readonly=on,file=$edk2/aarch64/QEMU_EFI-pflash.raw"
          -drive "if=pflash,format=raw,file=$(vars "$edk2/aarch64/vars-template-pflash.raw" arm64-vars.raw)")
    ;;
  rv64)
    # The virt machine wants both flash images padded to 32 MiB.
    if [[ ! -f $work/rv64-code.fd ]]; then
      cp "$edk2/riscv/RISCV_VIRT_CODE.fd" "$work/rv64-code.fd"
      truncate -s 32M "$work/rv64-code.fd"
    fi
    # -cpu max has Svpbmt (memory types in page tables); the default CPU doesn't.
    # A RISC-V IOMMU and edu behind it (K12e). The PCI one: QEMU 10.2 puts
    # only it in the RIMT (iommu-sys=on makes the device, no RIMT). At slot
    # 8, so the others keep their slots, and below edu: the RIMT routes the
    # requester ids above the IOMMU's own.
    # --iommu base: without interrupt remapping (no MSI_FLAT), so 32-byte
    # device contexts in a 2-level directory instead of 64-byte in 3.
    # off=off: out of reset in Bare, not Off, as the other arches' IOMMUs
    # pass DMA before the kernel takes them (the spec allows either); in
    # Off, the firmware's virtio-blk driver hangs on the data disk.
    iommu_options=,off=off
    case $iommu in
      intel) ;;
      base) iommu_options+=,intremap=off ;;
      *) echo "qemu.sh: --iommu on rv64 takes base" >&2; exit 2 ;;
    esac
    machine=virt,acpi=$acpi
    [[ -n $aia ]] && machine+=,aia=aplic-imsic
    qemu=(qemu-system-riscv64 -machine "$machine" -cpu max -device ramfb
          -device "riscv-iommu-pci,addr=0x8$iommu_options" -device edu,addr=0x10
          -drive "if=pflash,format=raw,unit=0,readonly=on,file=$work/rv64-code.fd"
          -drive "if=pflash,format=raw,unit=1,file=$(vars "$edk2/riscv/RISCV_VIRT_VARS.fd" rv64-vars.fd 32M)")
    ;;
  *)
    echo "qemu.sh: unknown arch '$arch'" >&2
    exit 2
    ;;
esac

# virtio-rng: edk2 offers EFI_RNG_PROTOCOL over it, the CPRNG's seed (K11b).
# virtio-keyboard (V2 7d): devmgr's virtio-input, at slot 0x11 on every
# machine, after edu, through the IOMMU (iommu_platform: QEMU's virtio
# bypasses it otherwise, taking the driver's I/O addresses as physical).
# virtio-tablet (D83): the pointer, devmgr's virtio-input again, at slot
# 0x14, the same way; absolute, as a desktop VM's pointer is, so it
# follows the host's without a grab. In test mode, a virtio-mouse too, at
# 0x15: the monitor's mouse_move is relative, which a tablet doesn't take.
# virtio-net (D82): devmgr's virtio-net at slot 0x12, the same way (and
# modern only: QEMU won't put a transitional device behind the IOMMU), on
# QEMU's user network, which reaches nothing outside (restrict=on) but an
# echo, cat, at 10.0.2.100!7 for boot-launch to dial; no option ROM
# (romfile=), so the firmware doesn't try to boot from it.
netdev=user,id=net0,restrict=on,guestfwd=tcp:10.0.2.100:7-cmd:cat
for f in "${forwards[@]}"; do netdev+=,hostfwd=tcp:127.0.0.1:${f%%:*}-:${f#*:}; done
for r in "${relays[@]}"; do
  netdev+=",guestfwd=tcp:10.0.2.100:${r%%:*}-cmd:bash -c 'exec 3<>/dev/tcp/127.0.0.1/${r#*:} && { cat <&3 & cat >&3; wait; }'"
done
[[ -n $bridge ]] && netdev=bridge,id=net0,br=$bridge
qemu+=(-m 512M -smp 4 -net none "${disk[@]}" -device virtio-rng-pci -device virtio-keyboard-pci,addr=0x11,iommu_platform=on
       -device virtio-tablet-pci,addr=0x14,iommu_platform=on
       -netdev "$netdev" -device virtio-net-pci,netdev=net0,addr=0x12,disable-legacy=on,iommu_platform=on,romfile=)
[[ -n $expect ]] && qemu+=(-device virtio-mouse-pci,addr=0x15,iommu_platform=on)
# A test starts from a new disk, unless it names its own (boot-persist's,
# kept across its boots); an interactive boot keeps its disk.
if [[ -z $datadisk ]]; then
  datadisk=$work/disk.img
  [[ -n $expect ]] && rm -f "$datadisk"
fi
[[ -f $datadisk ]] || "$vx" disk "$datadisk" 256M 'taisce:*' --man "$(cd "$(dirname "$0")/.." && pwd)"
qemu+=(-drive "if=none,format=raw,file=$datadisk,id=data"
       -device virtio-blk-pci,drive=data,addr=0x13,disable-legacy=on,iommu_platform=on)
if [[ -n $nvmedisk ]]; then
  [[ -n $expect && -z $keep ]] && rm -f "$nvmedisk"
  [[ -f $nvmedisk ]] || "$vx" disk "$nvmedisk" 256M 'taisce:*'
  qemu+=(-drive "if=none,format=raw,file=$nvmedisk,id=nvme" -device nvme,drive=nvme,serial=vectraos,addr=0x16)
fi
if [[ -n $sddisk ]]; then
  [[ -n $expect && -z $keep ]] && rm -f "$sddisk"
  [[ -f $sddisk ]] || "$vx" disk "$sddisk" 64M 'taisce:*'
  qemu+=(-drive "if=none,format=raw,file=$sddisk,id=sd" -device sdhci-pci,sd-spec-version=3,addr=0x18
         -device sd-card,drive=sd)
fi
if [[ -n $emmcdisk ]]; then
  [[ -n $expect && -z $keep ]] && rm -f "$emmcdisk"
  [[ -f $emmcdisk ]] || "$vx" disk "$emmcdisk" 64M 'taisce:*'
  qemu+=(-drive "if=none,format=raw,file=$emmcdisk,id=emmc" -device sdhci-pci,sd-spec-version=3,addr=0x19
         -device emmc,drive=emmc)
fi
if [[ -n $usb || -n $stickdisk ]]; then
  qemu+=(-device qemu-xhci,id=usb,addr=0x17)
fi
if [[ -n $usb ]]; then
  qemu+=(-device usb-hub,bus=usb.0,port=1 -device usb-mouse,bus=usb.0,port=1.1)
fi
if [[ -n $stickdisk ]]; then
  [[ -n $expect && -z $keep ]] && rm -f "$stickdisk"
  [[ -f $stickdisk ]] || "$vx" disk "$stickdisk" 64M 'taisce:*'
  # The stick is plugged in at the start; the other waits to be, and is
  # write protected (the drive's, as a card's switch would be).
  cp "$stickdisk" "$work/stick.ro.img"
  # As nodes (-blockdev), which outlive the device that pulling out
  # deletes, so the guest can plug the stick in again.
  qemu+=(-blockdev "driver=raw,node-name=stick,file.driver=file,file.filename=$stickdisk"
         -blockdev "driver=raw,node-name=stickro,read-only=on,file.driver=file,file.read-only=on,file.filename=$work/stick.ro.img"
         -device usb-storage,bus=usb.0,drive=stick,id=stick)
fi

if [[ -n $expect ]]; then
  console=$work/console.log
  : > "$console"
  # The monitor: backtraces and the guest's keys.
  socket=$work/monitor.sock
  # A Unix socket's path is under 108 bytes; a deep work dir's may not be.
  (( ${#socket} < 95 )) || socket=$(mktemp -u "${TMPDIR:-/tmp}/qemu-monitor.XXXXXX")
  rm -f "$socket" "$socket.qmp"
  monitor=(-monitor "unix:$socket,server=on,wait=off" -qmp "unix:$socket.qmp,server=on,wait=off")
  coproc vm { exec timeout -k 5 "$limit" "${qemu[@]}" -display none -serial stdio "${monitor[@]}" ${noreboot[@]+"${noreboot[@]}"} "$@" 2>&1; }
  pid=$vm_PID  # bash unsets vm_PID when the coproc ends
  # Its output, kept: bash unsets vm as well when it sees the coproc change
  # state, which a monitor command run meanwhile made it see on rv64.
  exec {out}<&"${vm[0]}"
  # A QEMU that printed nothing by its limit's last 10 s never ran the guest
  # (boot-venus's once stalled so on brimstone, in the host's EGL or GPU
  # driver as far as can be told): its host threads' states and stacks go to
  # <work-dir>/qemu-stall.txt before the timeout kills it, so such a stall
  # names itself. Linux only (ps -L; eu-stack if installed).
  # The watcher holds none of the run's output (ctest waits for its pipes to
  # close) and ends with qemu.sh.
  rm -f "$work/qemu-stall.txt"
  if [[ $(uname) == Linux ]] && (( limit > 20 )); then
    ( exec </dev/null >/dev/null 2>&1
      sleep $(( limit - 10 ))
      [[ -s $console ]] && exit 0
      q=$(pgrep -P "$pid" | head -1); [[ -n $q ]] || exit 0
      { date; ps -o pid,lwp,stat,wchan:32,comm -L -p "$q"
        ! command -v eu-stack >/dev/null || DEBUGINFOD_URLS= eu-stack -p "$q"; } > "$work/qemu-stall.txt" 2>&1
    ) & stall_watch=$!
    trap 'kill "$stall_watch" 2>/dev/null || true' EXIT
  fi
  kaslr_image=()
  status=1
  # What the guest asks of the monitor, in any line of its console,
  # before the line --test waits for and after (while --then runs, and
  # until QEMU exits with --exits).
  guest() {
    local line=$1 keys key
    # The guest moves the mouse: mouse_move DX DY and mouse_button N.
    if [[ $line =~ qemu:\ (mouse_move|mouse_button)((\ -?[0-9]+)+) ]]; then
      "$vx" qemu-monitor "$socket" "${BASH_REMATCH[1]}" ${BASH_REMATCH[2]} > /dev/null || true
    fi
    # The guest plugs a device in.
    if [[ $line =~ qemu:\ device_add\ ([^[:space:]]+) ]]; then
      reply=$("$vx" qemu-monitor "$socket" device_add "${BASH_REMATCH[1]}" || true)
      [[ -z $reply ]] || echo "qemu.sh: device_add: $reply" >&2
    fi
    # The guest pulls a device out.
    if [[ $line =~ qemu:\ device_del\ ([^[:space:]]+) ]]; then
      reply=$("$vx" qemu-monitor "$socket" device_del "${BASH_REMATCH[1]}" || true)
      [[ -z $reply ]] || echo "qemu.sh: device_del: $reply" >&2
    fi
    # The guest presses a key and releases it when it has seen what it wanted (key repeat): `keydown KEY`
    # and `keyup KEY`, each one QMP input event.
    if [[ $line =~ qemu:\ (keydown|keyup)\ ([^[:space:]]+) ]]; then
      key=${BASH_REMATCH[2]%$'\r'}
      "$vx" qemu-monitor "$socket" "${BASH_REMATCH[1]}" "$key" > /dev/null || true
    fi
    # The guest asks for keys: each through the monitor's sendkey.
    if [[ $line =~ qemu:\ sendkey\ (.+)$ ]]; then
      keys=${BASH_REMATCH[1]%$'\r'}
      for key in $keys; do "$vx" qemu-monitor "$socket" sendkey "$key" > /dev/null || true; done
    fi
  }
  while IFS= read -r line <&"$out"; do
    printf '%s\n' "$line"; printf '%s\n' "$line" >> "$console"
    # KASLR: where the kernel runs, so backtraces can name link addresses.
    if [[ $line =~ kaslr:\ image\ (0x[0-9a-f]+)-(0x[0-9a-f]+),\ link\ (0x[0-9a-f]+) ]]; then
      kaslr_image=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}")
    fi
    if [[ -n $registers_on ]]; then
      IFS='|' read -ra triggers <<< "$registers_on"
      for trigger in "${triggers[@]}"; do
        if [[ $line == *"$trigger"* ]]; then
          "$vx" qemu-monitor "$socket" backtrace "${kaslr_image[@]}" || true
          registers_on=
          break
        fi
      done
    fi
    guest "$line"
    # The guest turned itself off without the line: no point waiting. Its
    # reset's last lines come before QEMU exits (-no-reboot), and a test
    # may want one of them; a power-off or reset the hardware didn't do
    # ends in the kernel's "didn't act".
    if [[ $line == "croi kernel: the hardware didn't act"* ]] && [[ $line != *"$expect"* ]]; then
      break
    fi
    # A panic ends the run, and the test, unless it lets the guest reboot.
    if [[ -z $rebooting && $line == *"croi kernel: PANIC"* ]]; then
      panicked=1
      break
    fi
    if [[ $line == *"$expect"* ]]; then
      status=0
      if [[ -n $then ]]; then
        # The console goes on being copied meanwhile, so the guest never
        # waits for it to be read.
        ( while IFS= read -r l <&"$out"; do printf '%s\n' "$l"; printf '%s\n' "$l" >> "$console"; guest "$l"; done ) &
        drain=$!
        QEMU_LINE=$line QEMU_MONITOR=$socket bash -c "$then" || status=2
        kill "$drain" 2>/dev/null || true
      fi
      break
    fi
  done
  # The `log.dropped` budget (launcher(8)): a run that lost a debuglog
  # record has a hidden line, and fails.
  judge_drops() {
    local over
    over=$(grep -a -m1 'budget name=log\.dropped value=[1-9]' "$console") || return 0
    echo "qemu.sh: debuglog records dropped: ${over#*budget }" >&2
    status=1
  }
  if (( status == 2 )); then
    echo "qemu.sh: '$then' failed" >&2
    status=1
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    exit $status
  fi
  if (( panicked )); then
    # The rest of the report, until the reset ends QEMU.
    while IFS= read -r line <&"$out"; do printf '%s\n' "$line"; printf '%s\n' "$line" >> "$console"; done
    echo "qemu.sh: the kernel panicked" >&2
    wait "$pid" 2>/dev/null || true
    exit 1
  fi
  if (( status != 0 )); then
    echo "qemu.sh: '$expect' not seen" >&2
    if [[ -s $work/qemu-stall.txt ]]; then
      echo "qemu.sh: QEMU printed nothing, so never ran the guest; its host threads:" >&2
      cat "$work/qemu-stall.txt" >&2
    fi
  elif [[ -n $exits ]]; then
    # The rest of the console, until QEMU exits (EOF) or the timeout kills it.
    while IFS= read -r line <&"$out"; do
      printf '%s\n' "$line"; printf '%s\n' "$line" >> "$console"; guest "$line"
      if [[ -z $rebooting && $line == *"croi kernel: PANIC"* ]]; then panicked=1; fi
    done
    wait "$pid" 2>/dev/null && exited=0 || exited=$?
    if (( exited != 0 )); then
      echo "qemu.sh: QEMU didn't exit by itself (status $exited)" >&2
      status=1
    fi
    if (( panicked )); then
      echo "qemu.sh: the kernel panicked" >&2
      status=1
    fi
    judge_drops
    exit $status
  fi
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  judge_drops
  exit $status
else
  exec "${qemu[@]}" -nographic "$@"
fi
