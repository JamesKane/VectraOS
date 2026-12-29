# LLD M00-1: Targets and output

Milestone: [M0](../M00-toolchain.md). Reviewer: Opus, because every later module builds on these interfaces.
Status: accepted (round 3); amended with the code (§9).

## 1. Scope

The toolchain and how it is found; the build targets and their flags; the image
forms each produces; how `vx` is first built; the module description; the ELF
notes and the interface hash; the ESP disk image; the test and QEMU harness;
the M0 boot proof.

Not here: the loader of shared libraries (M3, [system §11](../../design/system.md)),
the real boot chain (M1), `vx` session commands (M5).

Checked on this machine before writing: `lld-link` output for both arches
starts under edk2 in QEMU 11.2; `ld.lld -pie` of freestanding objects built
`-fpie` leaves only `R_*_RELATIVE` relocations.

## 2. Types and ownership

| Thing | Owner | Notes |
|---|---|---|
| module | its directory's `module` file | the only declaration of the module (platform §7.1) |
| graph | `vx`, built afresh each run | read-only after checks |
| build output | `build/<variant>/<target>/<module>/` | `vx` owns `build/`; nothing is written outside it; deleting it is always safe |
| boot proof programs | `tests/m0/` | throwaway: M1's loader replaces them, and they are deleted then |

`<variant>` is `debug` or `release`. Release is the same build without `VX_DEBUG`.

## 3. Interfaces

### 3.1 Toolchain and discovery

LLVM major version **23** (decision 50): `clang`, `ld.lld`, `lld-link`,
`llvm-ar`, `llvm-readelf`, `clang-format`.

`./vx` at the root is a POSIX shell script and the **only** place tools are
searched for:

| Variable | Searched in order |
|---|---|
| `VX_LLVM_BIN` (clang, llvm-*) | the environment; `/opt/homebrew/opt/llvm@23/bin`, then `opt/llvm/bin`; the same under `/usr/local`; `/usr/lib/llvm-23/bin`; the directory of the **resolved** symlink `clang-23` on `PATH` |
| `VX_LLD_BIN` (ld.lld, lld-link) | the environment; `/opt/homebrew/opt/lld@23/bin`, then `opt/lld/bin`; the same under `/usr/local`; `VX_LLVM_BIN` |

A candidate of another major version is skipped. One named by the environment is
not skipped: it is an error.

Tools are always run by full path, never through `PATH`. If nothing fits, it
names what it found. It then
builds `tools/vx/*.c` and the shared sources `vx` uses (`lib/elf/*.c`,
`lib/sha256/*.c`, `lib/ifhash/*.c`, `lib/modfile/*.c`, `lib/image/*.c`, listed in
the script; they exist once, decision 46) into `build/host/vx` if that is missing or older than any
file under `tools/vx/`, `lib/elf/`, `lib/sha256/` or `lib/rt/include/`, or than
the script (headers count), with those `include/` directories on the path, and
`exec`s it with the two variables set.
There is no other bootstrap step. `vx` is hosted C23 using POSIX
(`posix_spawn`, `waitpid`, `poll`, `kill`, `flock`, `opendir`, `stat`) and no
third-party code.

QEMU and edk2 are found by `vx`, only when a command needs them: `VX_QEMU_ARM64`,
`VX_QEMU_AMD64`, `VX_EDK2_ARM64`, `VX_EDK2_AMD64`, then the Homebrew and
Debian/Ubuntu paths (`share/qemu/edk2-*-code.fd`, `AAVMF_CODE.fd`, `OVMF_CODE_4M.fd`).

### 3.2 Targets

Arch names are `arm64` and `amd64`. A **target** is an arch and an environment:

| Target | Clang triple | For |
|---|---|---|
| `<arch>-kernel` | `aarch64-` / `x86_64-unknown-none-elf` | kernel, boot proof program |
| `<arch>-user` | same | user programs and libraries |
| `<arch>-efi` | `aarch64-` / `x86_64-unknown-windows` | loader, boot stage |
| `host` | the host's default | `vx`, host tests |

Flags for all our code: `-std=c23 -Wall -Wextra -Werror -Wshadow -Wvla
-Wstrict-prototypes -Wmissing-prototypes -Wdate-time -g -fno-omit-frame-pointer
-ffile-prefix-map=<root>=. -ffile-prefix-map=<build dir>=build
-fno-strict-aliasing`. ELF targets add `-fno-unwind-tables
-fno-asynchronous-unwind-tables`; `efi` targets
`-mno-incremental-linker-compatible`, without which each COFF object carries a
time. `vx` passes absolute source paths, and the build
directory's prefix map after the root's; with relative paths the maps do not
take.

All but `host` add `-ffreestanding -nostdlibinc -fno-stack-protector
-ftrivial-auto-var-init=zero`; so only the compiler's freestanding headers
(`stddef.h`, `stdint.h`, `stdarg.h`, `stdckdint.h`, `limits.h`, `stdatomic.h`)
and ours can be included.

| Target | Adds |
|---|---|
| arm64-kernel | `-march=armv8.2-a -mgeneral-regs-only -mstrict-align -mno-outline-atomics -fpie -fvisibility=hidden -Xclang -fstack-clash-protection -Wframe-larger-than=2048 -fsanitize=bounds,signed-integer-overflow -fsanitize-trap=all` |
| amd64-kernel | `-march=ivybridge -mgeneral-regs-only -mno-red-zone -fpie -fvisibility=hidden -Xclang -fstack-clash-protection -Wframe-larger-than=2048` and the same sanitizers |
| arm64-user | `-march=armv8.2-a+fp16+dotprod+rcpc -fvisibility=hidden -Xclang -fstack-clash-protection`, and the code model below |
| amd64-user | `-march=ivybridge -fvisibility=hidden -Xclang -fstack-clash-protection`, and the code model below |
| arm64-efi | `-march=armv8.2-a -mgeneral-regs-only -mstrict-align -fshort-wchar -mno-stack-arg-probe -gdwarf` |
| amd64-efi | `-march=ivybridge -mgeneral-regs-only -mno-red-zone -fshort-wchar -mno-stack-arg-probe -gdwarf` |
| host | `-fsanitize=address,undefined -fno-sanitize-recover=all` for tests; `-O1` for `vx` |

A user `shlib`'s objects on amd64 also take `-mtls-dialect=gnu2` (TLS descriptors, [system §11.3](../../design/system.md)).

**Code model of user objects**, by the kind of module: `lib` and `shlib`
`-fPIC` (a `lib` goes into shared and static images alike); `program` and
`static` `-fPIE`.

`-Xclang` is not a stable interface, so a test looks for the probes (§7).
A `-gdwarf` is needed on `efi` targets: plain `-g` there emits CodeView, which
`-debug:dwarf` drops.

Optimisation is `-O2` in both variants. `-mstrict-align` is for code that runs
with the arm64 MMU off (platform §3.3).

**Data model.** The `efi` targets are LLP64 (`long` is 32 bits); the others are
LP64. Code never uses `long` or `unsigned long`: `uint64_t`, `size_t` and
`uintptr_t` say what is meant. `vx check` reports a use outside `tools/vx`
and lines marked `// vx-allow: long`. `uint64_t` is `unsigned long` on some
targets and `unsigned long long` on others, so it is printed with `VX_PRIu64`,
`VX_PRIx64`, `VX_PRId64` from `<rt/inttypes.h>`, made from clang's predefined
`__UINT64_FMTu__` and its siblings (`<inttypes.h>` needs a system header).

### 3.3 Image forms

Every link below also has `-z noexecstack -z max-page-size=4096
-z separate-loadable-segments --build-id=sha1 --orphan-handling=error` where
`ld.lld` takes it (the last only with a script).

| Kind | Link | Result |
|---|---|---|
| `static` | `ld.lld -pie --no-dynamic-linker -z text -z norelro -T lib/rt/static.ld` | ELF64 static PIE. Only `R_AARCH64_RELATIVE` / `R_X86_64_RELATIVE`; `vx` reads the output and fails on any other, on a `PT_INTERP`, on a segment both writable and executable, on two segments sharing a page, or on an undefined symbol |
| `efi` | `lld-link -subsystem:efi_application -entry:efi_main -nodefaultlib -Brepro -debug:dwarf` | PE32+, relocatable |
| `shlib` | `ld.lld -shared -soname lib<name>.so -z now -z relro -z text -z defs` | `lib<name>.so`; exports only what its public headers mark `VX_EXPORT` (`<rt/export.h>`; every `shlib` depends on `rt`) |
| `program` | `ld.lld -pie --dynamic-linker=/lib/ld -z now -z relro -z text -z nocopyreloc` | dynamic PIE |
| `lib` | `llvm-ar rcsD` | static archive, linked into images |

`program` and `shlib` are built and inspected in M0 and first run in M3. M3
adds `--hash-style=sysv --exclude-libs ALL` to both, and `--export-dynamic` to
`program` (what a header marks `VX_EXPORT` is a plugin's to call). `vx` reads
each with the loader's own parser and fails on what `ld` would refuse. A `shlib`
is built twice from the same objects: `lib<name>.so` for dynamic images and
`lib<name>.a`, which `static` images link, so one module graph serves both; its
`start` sources are in the `.a` and, for programs, in `lib<name>-start.a`.

`static.ld` names every allocated section, in this order, each group on its own
page: `.text.entry` and `.text`; `.rodata`, `.rela.dyn`, `.note.*`, `.dynsym`,
`.dynstr`, `.hash`, `.gnu.hash`; `.data`, `.data.rel.ro`, `.got`, `.got.plt`,
`.dynamic`, `.bss`. It also names, at address 0, the sections that are not
loaded: `.comment`, `.symtab`, `.strtab`, `.shstrtab` and the DWARF 5
`.debug_*` set. A section it does not name fails the link. It defines
`__image_start` and `__image_end`. A static image has no RELRO; it is relocated
by whoever loads it, never by itself. Its entry is `_start` in an assembly file.

**Interrupt and exception entry** is assembly (`.S`, preprocessed by clang)
that saves a frame and calls a C function. `__attribute__((interrupt))` is not
used. Kernel code has no FP or SIMD registers to save (`-mgeneral-regs-only`).

**Runtime symbols.** `lib/rt` provides `memcpy`, `memmove`, `memset`,
`memcmp`, `strlen`, the only symbols the compiler may call by itself. They are
built with `-fno-builtin` so they do not call themselves, hidden, and linked
into every image. In a host test build the same sources define `vx_memcpy` and
so on, leaving the host's and the sanitizer's alone. No compiler-rt: a use of a helper it would supply is a link
error.

### 3.4 Module description

A file named `module`, one directive per line, `#` comments. Unknown or
repeated directives are fatal with `file:line`.

    name rt                      # unique; the output name
    kind lib                     # lib | static | efi | shlib | program
    targets kernel user efi      # environments; default: all that fit the kind
    arches arm64 amd64           # default: both
    src mem.c format.c panic.c   # may repeat; relative to the module directory
    src.arm64 arm64/entry.S      # only for that arch (src.amd64 likewise); never for host
    deps elf                     # modules linked in or against
    # targets may also say host: a lib used only by vx and tests
    test test_format.c           # host test program; may repeat
    start start.c                # shlib: linked into each program that loads it
    provides api                 # program or shlib: carries this dep's interface hash
    requires api                 # program or shlib: was built against it (system §11.4)
    interface node.idl           # vx writes <name/node.h> from it (system §3.5)

Any `lib` builds for the host when a test or `vx` needs it. Headers for host
tests only are under `<module>/host/`, outside the public headers.
Public headers are under `<module>/include/<name>/` and are included as
`<name/header.h>`. A module sees its own directory and the `include/` of every
module it depends on, directly or through others. A public header may include
its own module's public headers, the compiler's, and those of the module's
`deps`. A cycle, an unknown dependency, two modules with one name or a
`deps` on a `static`, `efi` or `program` is an error. `vx` finds `module` files
by walking the tree, skipping `build/`, `docs/` and dot-directories.

Layout: `tools/vx/`, `lib/<name>/`, `boot/`, `kernel/`, `sys/`, `services/`,
`drivers/`, `apps/`, `tests/`, `docs/`. Directories appear with their first
module.

### 3.5 Commands

| Command | Does | Fails when |
|---|---|---|
| `./vx build [--arch A] [--release]` | every module for every target it declares | any compile, link or image check fails |
| `./vx test` | builds and runs each `test` as a host program with ASan and UBSan | a test exits non-zero |
| `./vx boot [--arch A] [--release] [--skip-timer]` | builds, writes the ESP image, runs QEMU, judges the serial log; `--skip-timer` is the broken proof of §7 | §4.3 |
| `./vx check` | clang-format differences; `long` uses; missing SPDX line | reports and exits 1; no build depends on it (decision 14) |
| `./vx repro` | builds twice into two directories and lists files that differ | reports only |

### 3.6 Runtime pieces

`lib/rt` also has `vx_format(out, ctx, fmt, ap)` and `vx_snprintf`, taking `%%
%c %s %.*s %d %u %x %p` with `l`, `ll`, `z` and a zero-padded width, marked
`__attribute__((format(printf, ...)))` so the compiler checks arguments; an
unknown conversion prints `%?` and takes no argument. `[[noreturn]] void
panic(const char *fmt, ...)` prints `panic: <message>` through two hooks the
image defines: `panic_write(const char *, size_t)` and `panic_halt(void)`. A
panic inside a panic goes straight to `panic_halt`.

### 3.7 ELF notes and the interface hash

Notes have owner `VectraOS`. Layout: standard ELF note, descriptor little-endian.

| Type | In | Descriptor |
|---|---|---|
| 1 stamp | every ELF image we link | four NUL-terminated strings in order: arch, variant, clang's exact version, kernel interface stamp (`0` until M1) |
| 2 interface | each `shlib` | library name, NUL, 32-byte hash |
| 3 needs | each image with `shlib` deps | per library: name, NUL, 32-byte hash; entries repeat to the end of the descriptor |

`vx` writes the notes as a generated assembly file assembled for the target and
linked in; `static.ld` and the shared link keep them.

The **interface hash** of a library is SHA-256 over, in order: for each file
under its `include/` sorted by relative path, the path and the file's
preprocessing tokens; then, for each dependency whose header a public header includes, sorted by
name, that module's name and hash, computed the same way. A dependency used
only inside the module does not change its hash. Comments and white space are not tokens, line splices
are joined first, each token is preceded by its length, and two facts that
white space carries are kept: where a preprocessor directive ends, and, for
each token inside a directive, whether white space precedes it (`#define
f (x)`, stringising). Not caught: spacing in an argument to a stringising macro
used outside a directive; accepted. The compiler's headers are covered by the
stamp. A public header that includes anything else not listed in §3.4 is an
error.

### 3.8 ESP disk image

`vx` writes, itself (no mtools): a 64 MiB raw disk, protective MBR, primary and
backup GPT, one EFI System Partition from 1 MiB, FAT32 with 512-byte clusters,
8.3 and long names, files from a list of (path, bytes). Every GUID, serial and
timestamp is fixed, so equal inputs give equal images. It refuses a file set
that does not fit, or a name FAT cannot hold, before writing anything.

### 3.9 Style (decision 51)

snake_case, a module prefix on every exported name, `UPPER_CASE` constants and
macros, 4-space indent, 100 columns, braces on the statement's line except for
functions. `.clang-format` is the definition. Every source file starts
`// SPDX-License-Identifier: BSD-2-Clause`.

## 4. Behaviour

### 4.1 A build

Load modules, check the graph, plan actions in dependency order. An action runs
if its output is missing, its record differs, or any input (from clang's `-MD`
file) is newer or gone. The record beside the output is the command line, the
exact clang and lld versions. What `vx` writes itself (notes, images) is
compared by content, so a changed `vx` that writes other bytes rewrites them. Outputs are written under
a temporary name and renamed, so an interrupted build leaves no half file that
looks current. Actions run in parallel up to the core count. The first failure
stops new actions, waits for the running ones and exits 1 with the failing
command.

### 4.2 Boot proof (`tests/m0`)

`loader` (efi; on the ESP as `\EFI\BOOT\BOOTAA64.EFI` or `BOOTX64.EFI`): reads `\vectra\proof.elf` from the volume it was started from,
checks it with `lib/elf` (64-bit, this arch, `PT_LOAD` sorted and not
overlapping, none writable and executable, sizes within the file, total at most
16 MiB, only relative relocations inside the image), allocates pages for it as
loader code, copies, zeroes BSS, relocates, cleans the data cache and
invalidates the instruction cache over it (arm64), takes the memory map, calls
`ExitBootServices` (retrying once with a fresh map) and jumps to the entry with
interrupts masked. Before exit it reports errors through the firmware console
and returns.

`proof` (static): installs its own stack and exception table, writes `proof:
up` to the serial port, programs the timer, unmasks, waits for one timer
interrupt, writes `proof: tick`, then calls `panic("proof: done")`. An
unexpected exception panics with its class and address. `panic_halt` powers the
machine off (PSCI `SYSTEM_OFF` by `hvc` on arm64; port `0xf4` of
`isa-debug-exit` on amd64) and otherwise halts.

The proof hard-codes QEMU's machines and says so: arm64 `virt`,
`gic-version=3`, entered at EL1: PL011 at `0x09000000`, GICD `0x08000000`,
GICR `0x080A0000`, virtual timer PPI 27. amd64 `q35`: COM1 `0x3f8`, 8259 masked, xAPIC at
`0xFEE00000`, own GDT and IDT, APIC timer on vector 32, on the firmware's page
tables. An arm64 entry that is not at EL1 panics.

### 4.3 Verdict

`vx boot` runs QEMU under TCG with a 60 s limit, then kills it:

    common: -display none -serial stdio -monitor none -net none -no-reboot -m 512
            -drive if=pflash,format=raw,readonly=on,file=<edk2 code>
            -drive file=<image>,format=raw,if=none,id=d -device virtio-blk-pci,drive=d
    arm64:  qemu-system-aarch64 -M virt,gic-version=3 -cpu cortex-a76
    amd64:  qemu-system-x86_64 -M q35 -cpu IvyBridge
            -device isa-debug-exit,iobase=0xf4,iosize=4

Only QEMU's standard output is judged, not its standard error. Both CPU options are needed: `virt`'s default runs no firmware here, and the
amd64 default lacks instructions `-march=ivybridge` may emit. No vars flash. It passes only if the log holds `proof: up`,
`proof: tick` and `panic: proof: done` in that order. A timeout, an early exit
or another `panic:` fails and prints the log's last 40 lines.

## 5. Concurrency

`vx` has one thread; parallelism is child processes, reaped with `waitpid`. Two
`vx` runs in one tree are not supported: an `flock` on `build/lock` (opened `O_CLOEXEC`, so no child holds it), released by
the kernel however `vx` ends, makes the second fail at once. On SIGINT or
SIGTERM `vx` kills its children, QEMU included. The boot proof runs on one core with interrupts masked
except inside the one wait.

## 6. Limits

| Limit | Value | On excess |
|---|---|---|
| modules; sources per module | 512; 256 | error naming the file |
| path | 1024 bytes | error |
| `module` file | 64 KiB | error |
| one header hashed | 1 MiB | error |
| FAT files; image | 256; 64 MiB | error before writing |
| proof image in memory | 16 MiB | loader refuses |

## 7. Tests

| Invariant | Broken on purpose by |
|---|---|
| format and memory functions | host tests against expected text; `memmove` with both overlaps; unknown conversion |
| `lib/elf` refuses a bad image | one crafted image per rule of §4.2, plus truncation at every byte of a good header |
| interface hash | comment and layout edits keep it; a changed type, macro body, `#define f (x)` against `f(x)`, `a+ +b` against `a++b`, a moved directive end each change it |
| module file errors | unknown directive, cycle, duplicate name, unknown dep: each names `file:line` |
| stack probes | a function with a 16 KiB frame, per ELF target, built with `-Wno-frame-larger-than`: its object must touch each page |
| image checks | a `static` with a writable and executable section; one with an undefined symbol |
| FAT and GPT | host test reads back every file with its own reader and checks both GPT CRCs; `mtools` reads the image when present; edk2 boots it |
| verdict | a proof built to skip the timer times out and fails |
| Linux host | `./vx test` and `./vx boot` in a Linux VM, reported |

No hardware.

## 8. Findings answered

F-platform-18 (one module graph: §3.4), -19 (no self-calling build: §3.1, §4.1),
-27 (one user environment: §3.2), -29 (names in one place).

## 9. Review record

| Round | Finding | Blocking? | Answer |
|---|---|---|---|
| 1 | 1 stack-clash flag rejected on `*-none-elf` | yes | `-Xclang`, and a probe test (§3.2, §7) |
| 1 | 2 user `lib` objects not position-independent | yes | code model by kind (§3.2) |
| 1 | 3 no DWARF in EFI images | yes | `-gdwarf` (§3.2) |
| 1 | 4 no soname; `program` link incomplete | yes | §3.3 |
| 1 | 5 `uint64_t` not portably printable | yes | `<rt/inttypes.h>` (§3.2) |
| 1 | 6 QEMU machine unspecified | yes | command lines (§4.3) |
| 1 | 7 stale objects after a tool update | yes | versions and `vx` hash in the record (§4.1) |
| 1 | 8 header rules contradictory | yes | §3.4, §3.7 |
| 1 | 9, 10 section placement, shared pages | no | §3.3 |
| 1 | 11 tool search | no | §3.1 |
| 1 | 12 what `vx` links; `tool` kind | no | shared sources listed; kind removed (§3.1, §3.4) |
| 1 | 13, 14 host builds of arch and runtime sources | no | §3.3, §3.4 |
| 1 | 15 `repro` false differences | no | second prefix map (§3.2) |
| 1 | 16 spacing and stringising | no | per token in directives; rest accepted (§3.7) |
| 1 | 17, 18, 19 stamp form, `%.*s`, `long` exemptions | no | §3.7, §3.6, §3.2 |
| 1 | 20, 21, 22 strict align, loader path, locking | no | §3.2, §4.2, §5 |
| 1 | 23 M0 page out of date; no LICENSE | no | both fixed with this round |
| 2 | 1 orphan handling fails on non-loaded sections | yes | named in `static.ld` (§3.3) |
| 2 | 2 bootstrap staleness misses headers | yes | every file in the shared directories (§3.1) |
| 2 | 3 to 6 probe test flag, absolute paths, lock inheritance, hash breadth | no | §7, §3.2, §5, §3.7 |

Amendments made with the code (no interface or invariant of another module
moved, so no new review): the host-only libraries and `host` headers (§3.1,
§3.4); three flags (§3.2); how in-process outputs are kept current (§4.1);
`--skip-timer` (§3.5). `lib/elf` accepts an unaligned relative relocation: a
packed descriptor in the amd64 proof holds one.
The Linux run (§7) was in Debian 13 arm64 and found one fault in the code, not
the design: the version check read Debian's snapshot date as the major version.
