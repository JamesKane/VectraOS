#!/usr/bin/env bash
# Builds one user program in Embedded Swift for one arch: its Main.swift plus Sys (system/sys: abi, api and backend/native, with the
# call stub and rt.c), one ELF at the start of user space.
#   tools/build-user.sh arm64|amd64 userboot|hello|crash OUT.elf
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tc="${ATHANOR_TOOLCHAIN_BIN:-$HOME/Library/Developer/Toolchains/swift-6.4.0-RELEASE.xctoolchain/usr/bin}"
arch="$1"; prog="$2"; out="$3"
if [ -n "${ATHANOR_TMP:-}" ]; then tmp="$ATHANOR_TMP"; mkdir -p "$tmp"; else tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT; fi
case "$arch" in
  arm64) triple=aarch64-none-none-elf; extra=(); cextra=() ;;
  amd64) triple=x86_64-unknown-none-elf; extra=(-Xcc -mno-red-zone); cextra=(-mno-red-zone) ;;
  *) echo "unknown arch $arch" >&2; exit 2 ;;
esac
ipc=0; echo=0; node=0; fdio=0; rcmod=0; virtio=0
case "$prog" in userboot|hwprobe|blkprobe|nvmeprobe|rgeprobe|blkd|inputprobe|radharc|linkd|launcher) virtio=1 ;; esac
case "$prog" in echod|echocall|echocount) ipc=1; echo=1 ;; dispatchtest) ipc=1 ;; nodeprobe|nodesrv|nodeget|flaky|launcher) ipc=1; node=1 ;; cat|commands|ringtest|disk|disk-test|install|update|plumbprobe|logprobe|bootfsd|about|inspector|preferences|guide|tracker|deskbar|vt|notices) ipc=1; node=1; fdio=1 ;; rc) ipc=1; node=1; fdio=1; rcmod=1 ;; esac
case "$prog" in userboot) mains=("$here/user/userboot/Main.swift") ;; radharc|desktop-test|taisced|linkd|fatfs|install|update|launcher|deskbar) mains=("$here/user/programs/$prog"/*.swift) ;; *) mains=("$here/user/programs/$prog/Main.swift") ;; esac
sys="$here/../system/sys"
lib="$sys/backend/native"
"$tc/clang" -target $triple ${cextra[@]+"${cextra[@]}"} -ffreestanding -c "$lib/call_$arch.S" -o "$tmp/call.o"
"$tc/clang" -target $triple ${cextra[@]+"${cextra[@]}"} -ffreestanding -fno-builtin -fPIE -O2 -c "$lib/rt.c" -o "$tmp/rt.o"
flags=(-target $triple -I "$sys/abi/include" -Xcc -std=c23 -enable-experimental-feature Lifetimes -enable-experimental-feature Embedded -enable-experimental-feature Extern -parse-as-library -wmo -Osize -Xfrontend -function-sections -Xfrontend -disable-stack-protector ${extra[@]+"${extra[@]}"})
# Sys is a module of its own (system/sys): every program imports it. SysABI is the ABI's values (abi.h, through abi/include's module).
"$tc/swiftc" "${flags[@]}" -module-name SysABI -emit-module -emit-module-path "$tmp/SysABI.swiftmodule" -c "$sys"/abi/*.swift -o "$tmp/sysabi.o"
"$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name Sys -emit-module -emit-module-path "$tmp/Sys.swiftmodule" -c "$sys"/api/*.swift "$lib"/*.swift -o "$tmp/sys.o"
objs=()
if [ "$virtio" = 1 ]; then
  "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name CroiMMIO -emit-module -emit-module-path "$tmp/CroiMMIO.swiftmodule" -c "$here"/user/pci/CroiMMIO.swift -o "$tmp/croimmio.o"
  "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name Virtio -emit-module -emit-module-path "$tmp/Virtio.swiftmodule" -c "$here"/../drivers/virtio/lib/{Transport,Queue,Devices}.swift -o "$tmp/virtio.o"
  "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name PCI -emit-module -emit-module-path "$tmp/PCI.swiftmodule" -c "$here"/user/pci/PCI.swift "$here"/user/pci/Ecam.swift "$here"/user/pci/BusManager.swift -o "$tmp/pci.o"
  objs=("$tmp/croimmio.o" "$tmp/virtio.o" "$tmp/pci.o")
  if [ "$prog" = blkprobe ] || [ "$prog" = blkd ]; then
    "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name VirtioBlk -emit-module -emit-module-path "$tmp/VirtioBlk.swiftmodule" -c "$here"/user/virtioblk/*.swift -o "$tmp/virtioblk.o"
    objs+=("$tmp/virtioblk.o")
  fi
  if [ "$prog" = nvmeprobe ] || [ "$prog" = blkd ]; then
    "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name Nvme -emit-module -emit-module-path "$tmp/Nvme.swiftmodule" -c "$here"/user/nvme/*.swift -o "$tmp/nvme.o"
    objs+=("$tmp/nvme.o")
  fi
  # The RTL8126: Croi's rge(3) chip code compiled as it is, over a DriverHost of Athanor's own (user/rge/driverhost), and the probe's rings.
  if [ "$prog" = rgeprobe ]; then
    "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name DriverHost -emit-module -emit-module-path "$tmp/DriverHost.swiftmodule" -c "$here"/user/rge/driverhost/*.swift -o "$tmp/driverhost.o"
    "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name Rge -emit-module -emit-module-path "$tmp/Rge.swiftmodule" -c "$here"/../drivers/net/rge/lib/Chip.swift "$here"/../drivers/net/rge/lib/RTL8126Code.swift "$here"/user/rge/*.swift -o "$tmp/rge.o"
    objs+=("$tmp/driverhost.o" "$tmp/rge.o")
  fi
  if [ "$prog" = inputprobe ] || [ "$prog" = radharc ]; then
    "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name VirtioInput -emit-module -emit-module-path "$tmp/VirtioInput.swiftmodule" -c "$here"/user/virtioinput/*.swift -o "$tmp/virtioinput.o"
    objs+=("$tmp/virtioinput.o")
  fi
  if [ "$prog" = linkd ]; then
    "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name VirtioConsole -emit-module -emit-module-path "$tmp/VirtioConsole.swiftmodule" -c "$here"/user/virtioconsole/*.swift -o "$tmp/virtioconsole.o"
    objs+=("$tmp/virtioconsole.o")
  fi
fi
if [ "$prog" = taisced ]; then
  "$tc/clang" -target $triple ${cextra[@]+"${cextra[@]}"} -ffreestanding -O2 -I "$here/../crypto/accel/include" -c "$here/user/taisce/td_aes_stub.c" -o "$tmp/td_aes_stub.o"
  "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name TDUnicode -emit-module -emit-module-path "$tmp/TDUnicode.swiftmodule" -c $(find "$here/../text/unicode/lib" -name "*.swift") -o "$tmp/tdunicode.o"
  "$tc/swiftc" "${flags[@]}" -I "$tmp" -I "$here/../crypto/accel/include" -module-name TDCrypto -emit-module -emit-module-path "$tmp/TDCrypto.swiftmodule" -c "$here"/../crypto/lib/*.swift -o "$tmp/tdcrypto.o"
  "$tc/swiftc" "${flags[@]}" -I "$tmp" -I "$here/../crypto/accel/include" -module-name Taisce -emit-module -emit-module-path "$tmp/Taisce.swiftmodule" -c "$here"/../fs/taisce/lib/*.swift -o "$tmp/taisce.o"
  "$tc/swiftc" "${flags[@]}" -I "$tmp" -I "$here/../crypto/accel/include" -module-name TaisceDisk -emit-module -emit-module-path "$tmp/TaisceDisk.swiftmodule" -c "$here"/user/taisce/DiskDevice.swift -o "$tmp/taiscedisk.o"
  objs+=("$tmp/td_aes_stub.o" "$tmp/tdunicode.o" "$tmp/tdcrypto.o" "$tmp/taisce.o" "$tmp/taiscedisk.o")
fi
# @IPCLibrary's plugin (system/ipc/macros), which CMake's vx target builds first.
plugin="$here/../.build/debug/IPCMacros"
plugargs=(-load-plugin-executable "$plugin#IPCMacros")
gfx=0; case "$prog" in gfxprobe|radharc|desktop-test|console|about|inspector|preferences|guide|tracker|deskbar|vt|notices) gfx=1 ;; esac
case "$prog" in radharc|desktop-test|taisced|blkd|fatfs|install|update|console|plumber|bootfsd|linkd|about|inspector|preferences|guide|tracker|deskbar|vt|notices) ipc=1; node=1 ;; esac
# mod NAME PATH...: a module of the Swift files under each path. A file in a later path replaces one of the same name in an earlier path:
# the original's directory comes first, then Athanor's own version of the files that reach the kernel.
mod() {
  local name="$1" low files=() f p kept
  shift
  low="$(echo "$name" | tr A-Z a-z)"
  for p in "$@"; do
    while IFS= read -r f; do
      kept=()
      for q in ${files[@]+"${files[@]}"}; do [ "$(basename "$q")" = "$(basename "$f")" ] || kept+=("$q"); done
      files=(${kept[@]+"${kept[@]}"} "$f")
    done < <(find "$here/../$p" -name "*.swift" | sort)
  done
  "$tc/swiftc" "${flags[@]}" "${plugargs[@]}" -I "$tmp" -module-name "$name" -emit-module -emit-module-path "$tmp/$name.swiftmodule" -c "${files[@]}" -o "$tmp/$low.o"
  objs+=("$tmp/$low.o")
}
if [ "$gfx" = 1 ]; then
  # The text and UI stack, as the same sources the Croi build compiles (tier 0): pure code over arrays, no Sys; order is the dependency order.
  mod TDUnicode text/unicode/lib; mod OpenType text/opentype/lib; mod Shape text/shape/lib; mod Raster text/raster/lib; mod MSDF text/msdf/lib
  mod GlyphAtlas text/atlas/lib; mod Light ui/light/lib; mod PixelKernels ui/kernels/lib; mod TextLayout text/layout/lib; mod NdbFile system/ndb/lib
  mod Themes ui/theme/lib; mod AccessTree ui/access/lib; mod UICore ui/core/lib
fi
if [ "$prog" = launcher ] || [ "$prog" = plumber ]; then mod Directives system/directives/lib; fi
# The loader of PIEs and their libraries (user/lib/loader), with system/ld's linker; CroiAbi (kernel/include) has linkmap(6)'s record.
if [ "$prog" = launcher ]; then flags+=(-Xcc -I"$here/../kernel/include"); mod Loader lib/elf/Elf system/ld/lib user/lib/loader; fi
if [ "$prog" = plumber ]; then mod Plumber services/plumber/lib; fi
if [ "$prog" = linkd ]; then mod NineP services/9gate/p9; mod CpuProtocol services/cpu/protocol; fi
if [ "$ipc" = 1 ]; then
  "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name Trace -emit-module -emit-module-path "$tmp/Trace.swiftmodule" -c "$here"/user/trace/*.swift -o "$tmp/trace.o"
  "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name IPCWire -emit-module -emit-module-path "$tmp/IPCWire.swiftmodule" -c "$here"/../system/ipc/wire/*.swift -o "$tmp/ipcwire.o"
  "$tc/swiftc" "${flags[@]}" -I "$tmp" -load-plugin-executable "$plugin#IPCMacros" -module-name IPC -emit-module -emit-module-path "$tmp/IPC.swiftmodule" -c "$here"/../system/ipc/runtime/*.swift -o "$tmp/ipc.o"
  objs+=("$tmp/trace.o" "$tmp/ipcwire.o" "$tmp/ipc.o")
  if [ "$echo" = 1 ]; then
    "$tc/swiftc" "${flags[@]}" -I "$tmp" -load-plugin-executable "$plugin#IPCMacros" -module-name EchoLib -emit-module -emit-module-path "$tmp/EchoLib.swiftmodule" -c "$here"/../system/ipc/tests/echo/*.swift -o "$tmp/echolib.o"
    objs+=("$tmp/echolib.o")
  fi
  if [ "$node" = 1 ]; then
    # The ring (design 02) Node's bulk reads and writes are made of: lib/ring/src, whose `Memory` protocol is why Node says `Sys.Memory`.
    "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name AthRing -emit-module -emit-module-path "$tmp/AthRing.swiftmodule" -c "$here"/lib/ring/src/*.swift -o "$tmp/athring.o"
    objs+=("$tmp/athring.o")
    "$tc/swiftc" "${flags[@]}" -I "$tmp" -load-plugin-executable "$plugin#IPCMacros" -module-name Node -emit-module -emit-module-path "$tmp/Node.swiftmodule" -c ${ATH_NODE_FILES:-"$here"/user/node/*.swift} -o "$tmp/node.o"
    objs+=("$tmp/node.o")
    if [ "$prog" = radharc ] || [ "$prog" = desktop-test ] || [ "$prog" = console ] || [ "$prog" = about ] || [ "$prog" = inspector ] || [ "$prog" = preferences ] || [ "$prog" = guide ] || [ "$prog" = tracker ] || [ "$prog" = deskbar ] || [ "$prog" = vt ] || [ "$prog" = notices ]; then mod Ring lib/ring/Ring; mod Kbdfs services/kbdfs/lib; mod InputDevice drivers/input/lib; mod Console services/console/lib; mod Fs services/fs/lib/Fs.swift services/fs/lib/Client.swift; mod Settings system/settings/lib; mod Radharc services/radharc/lib kernel-athanor/user/radharc/lib; fi
    if [ "$prog" = about ]; then mod Kit ui/kit/lib; mod AboutApp shell/about/app; fi
    if [ "$prog" = inspector ]; then mod Kit ui/kit/lib; mod InspectorApp shell/inspector/app; fi
    if [ "$prog" = preferences ]; then mod Kit ui/kit/lib; mod PreferencesApp shell/preferences/app; fi
    if [ "$prog" = guide ]; then mod Kit ui/kit/lib; mod Directives system/directives/lib; mod Guide system/guide/lib; mod GuideViewer shell/guide/lib; mod GuideApp shell/guide/app; fi
    if [ "$prog" = tracker ]; then mod Kit ui/kit/lib; mod Codecs codecs/lib; mod Tracker shell/tracker/lib; mod TrackerApp shell/tracker/app; fi
    if [ "$prog" = deskbar ]; then mod Kit ui/kit/lib; mod DeskbarApp shell/deskbar/app; fi
    if [ "$prog" = vt ]; then mod Kit ui/kit/lib; mod TerminalCore shell/vt/core; mod TerminalApp shell/vt/app; fi
    if [ "$prog" = notices ]; then mod Kit ui/kit/lib; mod Notices shell/notices/lib; mod NoticesApp shell/notices/app; fi
    if [ "$prog" = taisced ]; then mod Fs services/fs/lib/Fs.swift services/fs/lib/Client.swift; fi
    if [ "$prog" = blkd ] || [ "$prog" = disk ] || [ "$prog" = disk-test ] || [ "$prog" = install ]; then mod Sd drivers/block/lib/GPT.swift; fi
    if [ "$prog" = disk ] || [ "$prog" = disk-test ] || [ "$prog" = install ]; then mod DiskTool drivers/block/disk/lib; fi
    if [ "$prog" = fatfs ] || [ "$prog" = install ]; then mod Fat32 fs/fat32/lib; mod Fat32Disk kernel-athanor/user/fat32disk; fi
    if [ "$prog" = install ]; then mod InstallPlan system/install/lib; fi
    if [ "$prog" = update ]; then mod BootSlot lib/bootslot/BootSlot; mod UpdatePlan system/update/lib; fi
    if [ "$fdio" = 1 ]; then
      "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name FDIO -emit-module -emit-module-path "$tmp/FDIO.swiftmodule" -c "$here"/user/fdio/*.swift -o "$tmp/fdio.o"
      objs+=("$tmp/fdio.o")
    fi
    if [ "$prog" = about ] || [ "$prog" = inspector ] || [ "$prog" = preferences ] || [ "$prog" = guide ] || [ "$prog" = tracker ] || [ "$prog" = deskbar ] || [ "$prog" = vt ] || [ "$prog" = notices ]; then mod KitPlatform kernel-athanor/user/kitplatform/lib; fi
    # desktop-test opens a Kit window through Session (the popup and resize checks).
    if [ "$prog" = desktop-test ]; then mod Kit ui/kit/lib; mod KitPlatform kernel-athanor/user/kitplatform/lib; fi
    if [ "$rcmod" = 1 ]; then
      "$tc/swiftc" "${flags[@]}" -I "$tmp" -module-name Rc -emit-module -emit-module-path "$tmp/Rc.swiftmodule" -c "$here"/../shell/rc/lib/*.swift -o "$tmp/rc.o"
      objs+=("$tmp/rc.o")
    fi
  fi
fi
"$tc/swiftc" "${flags[@]}" -module-name "User_${prog//-/_}" -I "$tmp" -I "$here/../crypto/accel/include" -c "${mains[@]}" -o "$tmp/main.o"
# One segment for the headers and code, one for data: loadable at 128 GiB + 64 KiB (Crucible.userBase and a little).
"$tc/ld.lld" --error-limit=0 -nostdlib -static --gc-sections -z max-page-size=4096 -z common-page-size=4096 -z noseparate-code --no-rosegment \
  --image-base=0x2000010000 -e _start -o "$out" "$tmp/call.o" "$tmp/rt.o" "$tmp/sysabi.o" "$tmp/sys.o" ${objs[@]+"${objs[@]}"} "$tmp/main.o" $([ "$ipc" = 1 ] && echo "$tc/../lib/swift/embedded/$triple/libswiftUnicodeDataTables.a")
