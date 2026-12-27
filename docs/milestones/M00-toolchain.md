# M0: Toolchain

Needs: nothing. Host only. Work is in two repositories: the compiler in
`Vestra2`, the build tool and repository layout here.

## Goal

Vestra builds freestanding static arm64 and amd64 programs, a UEFI
application, and host test programs, from one build description. The linking
model is *designed* here, so that M3 and M8 do not start the language work.

## Scope

| In | Out |
|---|---|
| code generation for what M1 to M4 use | fibers and `Suspend` (SPEC §12.6, §12.7): the server model is one dispatcher thread ([system §3.4](../design/system.md)) |
| freestanding aarch64 and x86_64, hosted macOS arm64 | rv64, Linux host, C/C++ |
| soundness fixes to the checker | the effects library, portable SIMD (M10) |
| `vestra build` and `test`, manifests, repository layout, `vx` skeleton (Swift) | `vx` session commands (M5), `fmt`, `audit --stack` |
| linking model written and reviewed | its implementation (parts B and C below) |

## Vestra today (2026-12-27)

| Part | State (read in `Vestra2`, not run) |
|---|---|
| Specification | draft under a feature freeze; dynamic linking is now *required* and outside the freeze (SPEC §16), not yet specified |
| Compiler | `vestrac`, about 17k lines of Swift. Checks only. LLVM bridge is set up; no code generation, no `build` |
| Checker quality | 63 of 104 non-effects conformance programs as predicted (README). On unseen programs it accepted 23 of 78 mistakes (docs/04, an older snapshot) |
| Intermediate form | records ownership events, not values; cannot feed code generation (docs/04 §4.7) |
| Unspecified | package manifest, imports, constant-argument inference (SPEC §16) |
| Linking | `docs/07-dynamic-linking.md`, a second draft, committed, not part of SPEC |

[vestra-requirements.md](../architecture/vestra-requirements.md) "Today" lists
where docs/07 differs from [system §11](../design/system.md). The large
difference: docs/07 never replaces a library loaded with a program, and
VectraOS requires it (decision 2, the note on 33). The same page has the list
to hand to the compiler work, V-23 to V-30.

## What later milestones need from Vestra

| For | Needs |
|---|---|
| M1 loader, boot stage, kernel | monomorphized codegen; Tier V and Tier C ABIs (§13); `deinit`, drop flags, `throws`, closures, `dyn`; `Atomic` with orderings, volatile; `asm`, module `asm`, `@naked`, `@interrupt` with a frame; `@section`, `@symbol`, `addr`, `@noinit`; `@panic_handler`, runtime symbols; `@nofp`, `@cpu`; `@repr(C)` with `comptime` offsets; `@when`; `@extern("efiapi")` and PE32+ output (or ELF the converter takes); static PIE with relative relocations only; line tables and frame pointers |
| M1 tests | hosted target and `vestra test`; the same module built for host and target (F-drivers-51) |
| M2 | user-space core library: heap, collections, strings; `@thread_local` in a static program; syscall stubs; `linear` and `unique` across packages |
| M3 | reflection and `derive` enough to make wire encoding from types (§10); generics across packages; **part B** of linking |
| M4 | `Mmio` discharges, `@without(Alloc)`, package-level `forbid`, `audit --unsafe` |
| M5 | hosted target good enough for the host end of the session; crypto primitives as library code |
| M8 | **part C** of linking |
| M9, M10 | CPU crypto instructions; SIMD and floating point in user space |

## Parts and order

1. **Choose and record.** The linking model (LLD M00-2) and the output
   contract (M00-1). M00-2 first because it fixes what code generation may
   assume: the calling convention depends only on compiler, target and
   signature (V-08), no load-time code (V-14), one home per package (V-05),
   and a library's interface functions and changeable statics are reached
   through slots (V-24, V-25) so that it can be replaced under its users.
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
| A: design | V-01 and V-23 decided; the whole list checked against them | before M0 code | code generation ABI |
| B: load with the program | V-02 to V-09, V-14, V-15, V-19; **V-24 to V-27**, so that libraries are built replaceable from the first; V-13's static-program half is in M2 | during M3, **before** M3's loader is tested | M3 exit only |
| C: load at run time and reload | V-10, V-12, V-13's refusal in modules, V-17, V-18, V-20, V-22; V-28 to V-30 | during M5 to M7 | M8 |

V-24 to V-27 are in B though nothing is replaced before M8: they change how a
library is compiled and what its image carries. Adding them later would mean a
second code generator change and a rebuild of everything.

V-06 and V-07 are in B, not "with the first generic library" later: the
standard library exports generics from its first build. M3 is written so that
everything up to its loader links statically, so a late B delays only the
last step of M3 and nothing in M4 to M7.

## Interfaces others rely on

- `vestra build` for `aarch64` and `x86_64` freestanding, UEFI and hosted
  targets; `vestra test`; the manifest format.
- Output contract: ELF static PIE with `R_*_RELATIVE` only; PE32+ for loader
  and boot stage; the runtime symbol list; section and entry control.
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
| M00-2 | Linking, loading and reload | images, package homes, exports, interface hashes, loading tables, TLS, conformances, runtime symbols; the loader: read, check, map, bind, registry, refusal and unwind; `Image.open`, `find`, the three rules for modules; **generations of a library**: slots, the generation record, G1 to G5, binding statics to old storage, rebinding under running threads, plain and trusted packages, and the proof that the record covers every type a later generation can meet; retired-generation limits; answers V-01 to V-30; follows [system §11](../design/system.md). Takes in M03-4 and M08-2 | Fable: loader memory safety |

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
- M00-2 accepted, and SPEC and docs/07 record the linking model, library
  generations and the freeze exception.

## Risks and unknowns

- **Longest lead in the project**: a checker with known holes and no back end.
  Mitigation: order 2 to 4 above, and no fibers or SIMD yet.
- PE32+ from the toolchain or by converting ELF: not tried.
- Whether any §15 guarantee assumes a whole program is unchecked
  ([vestra-requirements](../architecture/vestra-requirements.md), Unknown).
- Library generations are a new design that no review has seen. It asks more
  of Vestra than docs/07 does, and the Vestra side may answer with changes.
  M00-2 is where that is settled, in at most three rounds.
- Whether Vestra expresses ranked lock tokens ([kernel §2.6](../design/kernel.md)).

## Questions

**44** (may a package with unchecked code reload on its author's assertion)
and **45** (should added `public` items and edits to generic bodies reload
live) in [open-decisions.md](../architecture/open-decisions.md). M00-2 assumes
the recommended answers. Decided: modules reload by Vestra's rules (33), and
libraries reload by generation because decision 2 requires it
([system §11](../design/system.md)); `vx` is written in Swift for build, image
and QEMU, and its session client in Vestra at M5 (34).
