# M0: Toolchain

Needs: nothing. Host only. Work is in two repositories: the compiler in
`Vestra2`, the build tool and repository layout here.

## Goal

Vestra builds freestanding static arm64 and amd64 programs, a UEFI
application, and host test programs, from one build description. The linking
model is Vestra's (SPEC §13 to §13.5); what VectraOS does with it is designed
here, so that M3 and M8 do not start the language work.

## Scope

| In | Out |
|---|---|
| code generation for what M1 to M4 use | fibers and `Suspend` (SPEC §12.6, §12.7): the server model is one dispatcher thread ([system §3.4](../design/system.md)) |
| freestanding aarch64 and x86_64, hosted macOS arm64 | rv64, Linux host, C/C++ |
| soundness fixes to the checker | the effects library, portable SIMD (M10) |
| `vestra build` and `test`, manifests, repository layout, `vx` skeleton (Swift) | `vx` session commands (M5), `fmt`, `audit --stack` |
| VectraOS's loader designed and reviewed against SPEC §13 to §13.5 | the compiler's implementation (parts B and C below) |

## Vestra today (2026-12-27)

| Part | State (read in `Vestra2`, not run) |
|---|---|
| Specification | draft under a feature freeze; dynamic linking is *required*, outside the freeze and specified in §13 to §13.5; the latest wording is unreviewed (§16) |
| Compiler | `vestrac`, about 17k lines of Swift. Checks only. LLVM bridge is set up; no code generation, no `build` |
| Checker quality | 63 of 104 non-effects conformance programs as predicted (README). On unseen programs it accepted 23 of 78 mistakes (docs/04, an older snapshot) |
| Intermediate form | records ownership events, not values; cannot feed code generation (docs/04 §4.7) |
| Unspecified | the rest of name qualification, constant-argument inference, package fetching and versions (SPEC §16) |
| Linking | SPEC §13.1 to §13.5, with reasons in `docs/07-dynamic-linking.md`; none of it built |

[vestra-requirements.md](../architecture/vestra-requirements.md) says what
Vestra provides, what VectraOS owes it and what is still wished for.

## What later milestones need from Vestra

| For | Needs |
|---|---|
| M1 loader, boot stage, kernel | monomorphized codegen; Tier V and Tier C ABIs (§13); `deinit`, drop flags, `throws`, closures, `dyn`; `Atomic` with orderings, volatile; `asm`, module `asm`, `@naked`, `@interrupt` with a frame; `@section`, `@symbol`, `addr`, `@noinit`; `@panic_handler`, runtime symbols; `@nofp`, `@cpu`; `@repr(C)` with `comptime` offsets; `@when`; `@extern("efiapi")` and PE32+ output (or ELF the converter takes); static PIE with relative relocations only; line tables and frame pointers |
| M1 tests | hosted target and `vestra test`; the same module built for host and target (F-drivers-51) |
| M2 | user-space core library: heap, collections, strings; `@thread_local` in a static program; syscall stubs; `linear` and `unique` across packages |
| M3 | reflection and `derive` enough to make wire encoding from types (§10); generics across packages; **part B** of linking, replaceable libraries' code generation included |
| M4 | `Mmio` discharges, `@without(Alloc)`, package-level `forbid`, `audit --unsafe` |
| M5 | hosted target good enough for the host end of the session; crypto primitives as library code |
| M8 | **part C** of linking |
| M9, M10 | CPU crypto instructions; SIMD and floating point in user space |

## Parts and order

1. **Choose and record.** The loader and reload design (LLD M00-2) and the
   output contract (M00-1). M00-2 first because it fixes what code generation
   must emit for VectraOS: images, the target's `system` and
   `replaceable-libraries`, and what the loader reads (SPEC §13.1, §13.3,
   §13.5).
2. **Soundness.** docs/04 §4.3 to §4.6: error paths, one loan analysis, the
   listed rules, a fresh unseen set. The kernel's ownership claims
   ([kernel](../design/kernel.md) §2.2, §2.6) rest on this.
3. **Value-complete intermediate form**, then monomorphization, then one
   narrow program end to end on the host (docs/04 §4.7, §4.8 steps 1 to 3).
4. **Full ABI**, then **freestanding**: QEMU arm64 first, amd64 in the same
   change where the construct is shared.
5. **Build description and `vx`** beside 3 and 4: one manifest graph
   ([platform §7.1](../design/platform.md)), one home per package
   ([system §11.3](../design/system.md)), disk image, FAT, QEMU runner.
   `vx` is written in Swift (decision 34).
6. **Host tests** as soon as 3 works; `lib/` modules that are pure (slot
   record, ELF, ACPI) can then start under M1's LLDs.

### The linking model split

| Part | Items | Due | Blocks |
|---|---|---|---|
| A: design | M00-2 accepted against SPEC §13 to §13.5 | before M0 code | code generation and output contract |
| B: load with the program | SPEC §13.1 to §13.3: exports, interface files and hashes, records, `vestra_start`, the manifest, the `system` target, relocations, V-09; and of **§13.5 how a replaceable library is compiled and described** | **before the first library is built for the VectraOS target** (M3 step 7) | M3 exit only |
| C: load at run time and reload | SPEC §13.4 (`loadable`, the package `image`), §13.5's `describe`, `compare`, `replaced`; V-22, V-31 to V-33 | during M5 to M7 | M8 |

The VectraOS target sets `replaceable-libraries = true`, so no library is ever
built for it without §13.5's code generation: import tables for the library's
own interface calls and lasting `static`s, the description and the record's
table. Nothing is replaced before M8, but adding this later would mean a second
code generator change and a rebuild of everything.

Generics across libraries and conformance checks are in B, not "with the first
generic library" later: the standard library exports generics from its first
build. M3 is written so that everything up to its loader links statically (as
stand-alone programs with an `entry`), so a late B delays only the last step of
M3 and nothing in M4 to M7.

## Interfaces others rely on

- `vestra build` for `aarch64` and `x86_64` freestanding, UEFI and hosted
  targets; `vestra test`; the manifest format.
- Output contract: ELF static PIE with `R_*_RELATIVE` only; PE32+ for loader
  and boot stage; the runtime symbol list (hidden in each image) and relocation list; section and entry control.
- A compiler identity string usable in the build stamp.
- Repository layout (proposed): `boot/`, `kernel/`, `lib/`, `sys/`,
  `services/`, `drivers/`, `apps/`, `tools/vx/`, `docs/`; the compiler stays
  in its own repository, pinned by commit.

## Findings to close

F-platform-18, -19 (one module graph, no self-calling build), -26 (compiler
workarounds: fix the compiler, do not copy them), -27 (one tier), -29 (one set
of [names](../architecture/names.md)).

## Low-level designs

| id | Title | Must settle | Reviewer |
|---|---|---|---|
| M00-1 | Targets, ABI and output | Tier V lowering, hidden capability parameters, `throws` and `deinit` on every exit, interrupt entry, linker control, PE32+ route, runtime symbols, `@nofp`, debug info | Opus: a shared interface |
| M00-2 | Linking, loading and reload | how the root meets SPEC §13.3; which packages the root exports; `ld`: read, check, map, relocate, bind, call `vestra_start`, registry, refusal and unwind; thread-local blocks; the open function on `Image.check` and `adopt`; replacing libraries (§13.5's list of what the system owes): descriptions kept, barrier, table words changed under running threads, `replaced`, `adopt` against replacement; retired-generation limits; follows [system §11](../design/system.md). Takes in M03-4 and M08-2 | Fable: loader memory safety |

Notes, no LLD (the design page settles it, or a mistake is cheap to fix):

- **M00-3 Packages and build**: [platform §7.1](../design/platform.md) gives the shape and a wrong manifest is edited. Watch: module graph, `cfg`, `forbid`, host/target sharing, the remote set's dependency check (remote-loop R3, R4), `vx` (Swift) split from `vestra`.

## Hardware sessions

None.

## Exit criteria

- A Vestra program boots under edk2 in QEMU arm64 and amd64 (UEFI application,
  then a static PIE it loads) and writes to the serial port; it takes a timer
  interrupt and panics through its own handler.
- The same pure module runs under `vestra test` on the host and on target.
- The conformance suite and a fresh unseen set, both reported.
- The image built twice from a clean tree; differences reported.
- M00-2 accepted against the SPEC text of the day.

## Risks and unknowns

- **Longest lead in the project**: a checker with known holes and no back end.
  Mitigation: order 2 to 4 above, and no fibers or SIMD yet.
- PE32+ from the toolchain or by converting ELF: not tried.
- SPEC's linking text is unreviewed in its latest wording and unimplemented
  (§16). Building it may change it, and M00-2 and system §11 with it.
- Whether Vestra expresses ranked lock tokens ([kernel §2.6](../design/kernel.md)).

## Questions

None open. Decided: VectraOS follows Vestra's linking rules (33, and SPEC §13
to §13.5); libraries reload because decision 2 requires it; reloading is the
author's word for unchecked code (44) and interface changes need a restart (45)
([open-decisions.md](../architecture/open-decisions.md)); `vx` is written in
Swift for build, image and QEMU, and its session client in Vestra at M5 (34).
