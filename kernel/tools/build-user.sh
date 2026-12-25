#!/usr/bin/env bash
# Builds one user program in Embedded Swift for one arch: its Main.swift plus Sys (system/sys: abi, api, backend/native and backend/bare,
# which stands in for the floor), one ELF at the start of user space.
#   tools/build-user.sh arm64|amd64 userboot|hello|crash OUT.elf
# ATHANOR_USER_CACHE=DIR: the modules it compiles are kept there, and one compiled before from the same sources, with the same flags and modules
# under it, is copied from there: the programs of a tree share theirs. OUT.elf.d is written beside the program, a make rule that names every file
# it was made from and the directories they are in, whose times say when a file is added.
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
ipc=0; echo=0; node=0; fdio=0; devices=""
# devices: the PCI devices' side of a program: `manager` (it holds the root lease, and hands functions out) or `driver` (it is handed them).
case "$prog" in userboot|hwprobe|launcher) devices=manager ;; inputprobe) devices=driver ;; esac
case "$prog" in echod|echocall|echocount) ipc=1; echo=1 ;; dispatchtest) ipc=1; echo=1 ;; nodesrv|nodeget|flaky|launcher) ipc=1; node=1 ;; plumbprobe|logprobe) ipc=1; node=1; fdio=1 ;; esac
case "$prog" in userboot) mains=("$here/user/userboot/Main.swift") ;; launcher) mains=("$here"/../system/launch/launcher/{Main,Root,Volume,Push}.swift) ;; inputprobe) mains=("$here/user/programs/$prog"/*.swift) ;; *) mains=("$here/user/programs/$prog/Main.swift") ;; esac
# A driver's parts that are a program's own files where it is built for Croi (drivers/net/rge), and the input devices' hub, radharc's.
sys="$here/../system/sys"
cache="${ATHANOR_USER_CACHE:-}"; sum=shasum; command -v sha1sum >/dev/null 2>&1 && sum=sha1sum
used=("$here/tools/build-user.sh"); modules=""; under=""
# object SOURCE OUT FLAG...: one C or assembly file.
object() {
  local src="$1" o="$2"; shift 2
  used+=("$src")
  "$tc/clang" -target $triple ${cextra[@]+"${cextra[@]}"} -ffreestanding "$@" -c "$src" -o "$o"
}
# unit NAME OBJECT FILE...: the module NAME from FILEs into $tmp, with `flags` and `plugargs`. Its key is all it is made of: the flags, the files, the
# headers, the plugin, and the keys of the modules compiled before it, which it may import. The cache has one entry for a name, flags and those
# modules' names, so it doesn't grow with each edit.
unit() {
  local name="$1" o="$2" key entry; shift 2
  used+=("$@")
  if [ -n "$cache" ]; then
    key="$({ printf '%s\n' "$tc" "${flags[@]}" ${plugargs[@]+"${plugargs[@]}"} "$under" "$headers" "$@"; cat "$@"; } | $sum | cut -c1-40)"
    entry="$cache/$name-$(printf '%s\n' "${flags[@]}" ${plugargs[@]+"${plugargs[@]}"} "$modules" "$@" | $sum | cut -c1-16)"
    under="$under$key"; modules="$modules $name"
    # The key is read again after the copies: another program's build may be putting a newer one there.
    if [ "$(cat "$entry/key" 2>/dev/null)" = "$key" ] && cp "$entry/$name.swiftmodule" "$tmp/" 2>/dev/null && cp "$entry/$name.o" "$tmp/$o" 2>/dev/null \
      && [ "$(cat "$entry/key" 2>/dev/null)" = "$key" ]; then return; fi
  fi
  "$tc/swiftc" "${flags[@]}" ${plugargs[@]+"${plugargs[@]}"} -I "$tmp" -module-name "$name" -emit-module -emit-module-path "$tmp/$name.swiftmodule" -c "$@" -o "$tmp/$o"
  [ -n "$cache" ] || return 0
  mkdir -p "$entry"
  rm -f "$entry/key"
  cp "$tmp/$name.swiftmodule" "$entry/$name.swiftmodule.$$" && mv -f "$entry/$name.swiftmodule.$$" "$entry/$name.swiftmodule"
  cp "$tmp/$o" "$entry/$name.o.$$" && mv -f "$entry/$name.o.$$" "$entry/$name.o"
  printf '%s\n' "$key" >"$entry/key.$$" && mv -f "$entry/key.$$" "$entry/key"
}
lib="$sys/backend/native"; bare="$sys/backend/bare"
object "$lib/call_$arch.S" "$tmp/call.o"
# The stamp of the kernel's interface (floor/entry/stamp.S), as cmake/CroiUser.cmake has it.
golden="$here/tests/abi-golden.txt"; used+=("$golden" "$sys/floor/entry/stamp.S")
sum256="shasum -a 256"; command -v sha256sum >/dev/null 2>&1 && sum256=sha256sum
object "$bare/start_$arch.S" "$tmp/start.o" -DATH_ABI_STAMP="0x$($sum256 <"$golden" | cut -c1-16)"
object "$bare/rt.c" "$tmp/rt.o" -fno-builtin -fPIE -O2
object "$lib/words.c" "$tmp/words.o" -fno-builtin -fPIE -O2
# The retains that keep a short String whole, in place of the toolchain's weak ones, as cmake/CroiUser.cmake has them.
object "$sys/floor/bridge.c" "$tmp/bridge.o" -fno-builtin -fPIE -O2
flags=(-target $triple -I "$sys/abi/include" -Xcc -std=c23 -enable-experimental-feature Lifetimes -enable-experimental-feature Embedded -enable-experimental-feature Extern -parse-as-library -wmo -Osize -Xfrontend -function-sections -Xfrontend -disable-stack-protector ${extra[@]+"${extra[@]}"})
# Sys is a module of its own (system/sys): every program imports it. SysABI is the ABI's values (abi.h, through abi/include's module).
# The headers any of it may include: C's are found by their paths, so all count.
heads=("$sys"/abi/include/* "$here"/kernel/include/athanor/*.h "$here/../user/include/croi/mmio.h")
used+=("${heads[@]}")
plugargs=()
headers="$(cat "${heads[@]}" | $sum | cut -c1-40)"
unit SysABI sysabi.o "$sys"/abi/*.swift
unit Sys sys.o "$sys"/api/*.swift "$lib"/*.swift "$bare"/*.swift
objs=()
if [ "$prog" = smpstress ]; then
  object "$here/user/programs/smpstress/Child.S" "$tmp/child.o"
  objs+=("$tmp/child.o")
elif [ "$prog" = conformance ]; then
  object "$here/user/programs/conformance/Wait.S" "$tmp/wait.o"
  objs+=("$tmp/wait.o")
fi
# @IPCLibrary's plugin (system/ipc/macros), which CMake's vx target builds first.
plugin="$here/../.build/debug/IPCMacros"
plugargs=(-load-plugin-executable "$plugin#IPCMacros")
headers="$headers$([ "$ipc" = 0 ] || $sum <"$plugin" | cut -c1-40)"
gfx=0; case "$prog" in gfxprobe) gfx=1 ;; esac
# mod NAME PATH...: a module of the Swift files under each path.
mod() {
  local name="$1" low files=() f p trees=()
  shift
  low="$(echo "$name" | tr A-Z a-z)"
  for p in "$@"; do trees+=("$here/../$p"); done
  while IFS= read -r f; do files+=("$f"); done < <(find "${trees[@]}" -name "*.swift" | sort)
  unit "$name" "$low.o" "${files[@]}"
  objs+=("$tmp/$low.o")
}
if [ -n "$devices" ]; then
  # The driver host (drivers/host; croi/ is its half for Croi's objects), with the registers' accessors as Croi's C module (user/include).
  flags+=(-I "$here/../user/include")
  mod DriverHost drivers/host/{Device,DMA,DMAMemory,Granted,HostShutdown,Notice,PCI,Registers}.swift
  if [ "$devices" = manager ]; then mod DevMgrPCI drivers/devmgr/pci/{PCI,Ecam,FunctionStop,BusManager,RootLease}.swift; fi
  case "$prog" in inputprobe) mod Virtio drivers/virtio/lib ;; esac
  case "$prog" in inputprobe) mod VirtioInput drivers/input/virtio-input/lib ;; esac
fi
if [ "$gfx" = 1 ]; then
  # The text and UI stack, as the same sources the Croi build compiles (tier 0): pure code over arrays, no Sys; order is the dependency order.
  mod TDUnicode text/unicode/lib; mod OpenType text/opentype/lib; mod Shape text/shape/lib; mod Raster text/raster/lib; mod MSDF text/msdf/lib
  mod GlyphAtlas text/atlas/lib; mod Light ui/light/lib; mod PixelKernels ui/kernels/lib; mod TextLayout text/layout/lib; mod NdbFile system/ndb/lib
  mod Themes ui/theme/lib; mod AccessTree ui/access/lib; mod UICore ui/core/lib
fi
if [ "$prog" = screenlog ]; then mod Ring lib/ring/Ring; mod TDUnicode text/unicode/lib; mod Console services/console/lib; fi
if [ "$prog" = launcher ]; then mod Directives system/directives/lib; fi
# The loader of PIEs and their libraries (user/lib/loader), with system/ld's linker; CroiAbi (system/sys/host/abi/include) has linkmap(6)'s record.
if [ "$prog" = launcher ]; then
  flags+=(-Xcc -I"$here/../system/sys/host/abi/include")
  heads=(); while IFS= read -r f; do heads+=("$f"); done < <(find "$here/../system/sys/host/abi/include" -type f | sort)
  used+=("${heads[@]}"); headers="$headers$(cat "${heads[@]}" | $sum | cut -c1-40)"
  mod Loader lib/elf/Elf system/ld/lib user/lib/loader
fi
if [ "$ipc" = 1 ]; then
  unit Trace trace.o "$here"/user/trace/*.swift
  unit IPCWire ipcwire.o "$here"/../system/ipc/wire/*.swift
  unit IPC ipc.o "$here"/../system/ipc/runtime/*.swift
  objs+=("$tmp/trace.o" "$tmp/ipcwire.o" "$tmp/ipc.o")
  if [ "$echo" = 1 ]; then
    unit EchoLib echolib.o "$here"/../system/ipc/tests/echo/*.swift
    objs+=("$tmp/echolib.o")
  fi
  if [ "$node" = 1 ]; then
    mod Ring lib/ring/Ring
    mod Node system/node/lib
    if [ "$prog" = launcher ]; then mod Proc services/proc/lib; mod Fs services/fs/lib; mod CrashLog lib/crashlog/CrashLog; mod CrashD services/crashd/lib; mod Launch system/launch/lib system/launch/native; fi
    if [ "$fdio" = 1 ]; then
      [ -f "$tmp/Fs.swiftmodule" ] || mod Fs services/fs/lib
      mod FDIO system/fdio/lib system/fdio/native/Startup.swift
    fi
  fi
fi
used+=("${mains[@]}")
"$tc/swiftc" "${flags[@]}" -module-name "User_${prog//-/_}" -I "$tmp" -I "$here/../crypto/accel/include" -c "${mains[@]}" -o "$tmp/main.o"
# One segment for the headers and code, one for data: loadable at 128 GiB + 64 KiB (Crucible.userBase and a little).
"$tc/ld.lld" --error-limit=0 -nostdlib -static --gc-sections -z max-page-size=4096 -z common-page-size=4096 -z noseparate-code --no-rosegment \
  --image-base=0x2000010000 -e _start -o "$out" "$tmp/call.o" "$tmp/start.o" "$tmp/rt.o" "$tmp/words.o" "$tmp/bridge.o" "$tmp/sysabi.o" "$tmp/sys.o" ${objs[@]+"${objs[@]}"} "$tmp/main.o" $([ "$ipc" = 1 ] && echo "$tc/../lib/swift/embedded/$triple/libswiftUnicodeDataTables.a")
# As cmake/CheckNoPlaceholder.cmake: the text a value without a description becomes.
! grep -qa 'cannot print value in embedded Swift' "$out" || { echo "$out puts a value with no description into a String: print its rawValue or a text of its own" >&2; rm -f "$out"; exit 1; }
# What it was made from, for ninja: each file, and each directory that has one.
printf '%s\n' "${used[@]}" | awk -v out="$out" -v at="$PWD" '
  { path = substr($0, 1, 1) == "/" ? $0 : at "/" $0
    n = split(path, part, "/"); m = 0
    for (i = 2; i <= n; i++) { if (part[i] == "..") m--; else if (part[i] != "." && part[i] != "") keep[++m] = part[i] }
    path = ""; for (i = 1; i <= m; i++) { if (i == m) seen[path] = 1; path = path "/" keep[i] }
    seen[path] = 1 }
  END { printf "%s:", out; for (p in seen) { gsub(/ /, "\\ ", p); printf " %s", p }; print "" }' >"$out.d"
