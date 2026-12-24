# VectraOS: directives for work in this repository

VectraOS is a capability microkernel OS for edge hardware, written in
Embedded Swift 6.4 with C23 where necessary. Read `docs/principles.md`
before designing anything. Read `docs/decisions/` before changing
anything that a decision covers.

## The rules that most often matter

- **One mechanism per job** (principle 1). Before adding a mechanism, name
  the one it replaces or explain why none exists. When croi, todhchai and
  NeoVectra solved the same problem, `docs/provenance.md` says which one
  wins. Do not import the loser.
- **Nodes for control, rings for bulk.** There is one ring format
  (architecture §3) and one wire format (D6). Do not define another.
- **Every promise is a budget with a running check.** A new budget lands
  together with its check and a milestone. Never loosen a budget in the
  change that would otherwise fail it (`docs/performance.md`).
- **Nothing third-party on the device** (D4). Host tools may use third-party
  compilers only to produce our artifact formats.
- **C23 only where Swift can't reach.** Each C file says why in its header
  comment.
- **A change to behaviour changes its page** (D86), in the same commit:
  `man/<section>/<page>`, in guide(6). Something new comes with its page,
  never a row in `man/missing`, and `vx man --check` (run by `vx ci`)
  fails otherwise. Keep the text clean: a page says what the system does,
  its limits, and its known bugs (BUGS). It never says which milestone,
  step, decision or source repository added or changed it; that history
  is in git and `docs/`.
- **New tests are Embedded Swift** (D20): a suite file in `user/test/swift/`
  with named checks (`Check.swift`), in a program that an image starts, and
  a ctest that reads its lines (`kernel-athanor/tools/check-*.sh`). What
  needs no machine is a host test.

## Toolchain

- Swift 6.4.0 through swiftly, pinned by `.swift-version`. Use the clang,
  lld and llvm-objcopy bundled with it.
- Outside the repository, swiftly picks its default toolchain (6.3.1 on
  this machine). That toolchain crashes compiling Embedded atomics, so call
  6.4.0's `swiftc` by its path in scratch experiments.
- You also need QEMU with edk2 from `/usr/share/edk2`; on a Mac, Homebrew's
  QEMU is found by CMake, which derives that layout under `build/<arch>/edk2`
  (`cmake/Edk2.cmake`; `-DCROI_EDK2_DIR=` overrides). Tier 1's toolchain
  builds on a Mac too (`tools/toolchain/README.md`, "On macOS"; no Homebrew
  libraries linked). CMake runs `vx`
  for its build steps (elf2efi, mkbootfs)
  and builds it with SwiftPM first, so nothing outside the Swift toolchain,
  CMake, Ninja, QEMU and bash is needed. There is no Python.
- SwiftPM's one dependency is swift-syntax (the IPC macro and idlc,
  host-only under D4), pinned `exact:` in `Package.swift`; `Package.resolved`
  isn't tracked. Without network, point SwiftPM at a local clone with
  `swift package config set-mirror --original
  https://github.com/swiftlang/swift-syntax.git --mirror PATH` (kept in the
  untracked `.swiftpm/`).
- Tier 1 (C, C++ and full Swift programs, D47) needs the `*-vectraos`
  toolchain, built from source by `tools/toolchain` into `.cache/toolchain`
  (its README: about 20 minutes on brimstone (Linux) and about 17 on
  an Apple-silicon Mac, which builds it too; several GB a link, so warn
  the other sessions and cap `LINK_JOBS`). Without it, the tree builds and tests as
  before; with it, `cmake/Tier1.cmake` adds tier 1's sysroot and programs.

## Imported code

`IMPORTS.tsv` records every file lifted from croi, todhchai or NeoVectra:
its path here, the source repository, the commit and the source path.
Imported files stay byte-identical to their source when imported, so
`git diff --no-index` against the source shows exactly what changed.
- When you lift a file, add its row in the same commit.
- When you rewrite a file completely, delete its row.

## Build: `vx`

`vx` is the front door (D11). SwiftPM builds `vx` and the host tests;
CMake/Ninja builds the images, with one tree per arch under `build/<arch>/`.

    swift build --product vx && .build/debug/vx ci   # everything vx ci checks
    .build/debug/vx test --changed                   # only what the change risks (D88)
    .build/debug/vx test arm64                       # one arch: build + QEMU tests
    .build/debug/vx boot arm64                       # boot interactively (Ctrl-A x quits)
    .build/debug/vx bench                            # the budgets on the Orange Pi 6 Plus (advisory)
    .build/debug/vx loc                              # size budgets
    .build/debug/vx man TITLE                        # the manual (D86); --check
    .build/debug/vx rc-oracle                        # our rc against 9front's (D70)
    .build/debug/vx hardware                         # the hardware support list (D66)

- Each step's output goes to `build/vx/<step>.log`. On failure, vx shows
  the log's tail.
- **Test what a change risks; the full suite closes a milestone** (D88).
  During a milestone, run `vx test --changed` (`--plan` to see it first),
  not the full suite after each step. `docs/risk.tsv` maps paths to the
  tests they risk: a new test or test target gets its row in the same
  change (`vx test --check`, in `vx ci`), and a map that missed
  something is fixed in the map. `vx ci` on every arch is the exit.
- `vx test` runs an arch's QEMU tests in parallel (`ctest -j`, a boot
  for every four host CPUs), one arch after another. No arch's run may
  take over 5 minutes on a local, quiet machine (a shared build server's
  times aren't judged); a check that flakes is removed, not retried.
- The arches are amd64 and arm64. The kernel has no rv64 yet: the
  devicetree code (`lib/fdt`, `lib/dtacpi`), `firmware/dts` and the board's
  notebook are kept for it.
- `vx bench` boots the release's board image on the Orange Pi 6 Plus
  (the only test hardware) and judges against `bench/history/sky1.tsv`,
  which holds seconds or counts. It is advisory. Record only from a
  committed tree. It is never run on brimstone or in `vx ci`.
- Budget names, and the noise allowed for each, are in
  `tools/bench/lib/Rules.swift`. Limits come from the boot's own
  `budget ... limit=` lines.

## Status

`docs/roadmap.md` opens with where things stand; read it before planning
work, and keep it current. This section holds only what constrains work
here.

- **The kernel is Athanor** (`docs/athanor-rework-scope.md`). Croi, the
  kernel before it, is in git's history only: §13 there names the commit of
  each part, its design notes (`docs/kernel/design`) among them. Programs
  that don't build on Athanor yet are listed in `docs/unported.md`; their
  sources stay.
- **The kernel's calls** are the ath-* pages of the manual's section 2. Their
  number has a ceiling that only goes down (D227, `vx loc --check`).
- **V0 to V7 and V6f are done.** What V6f left is in V6h, usability from
  daily driving. V6b, the Orange Pi RV2, is paused: its notebook's
  "Handoff, 2026-11-02" (`docs/boards/orangepi-rv2/README.md`) says where.
- **Driver sources.** The Orange Pi 6 Plus's drivers are written from
  chinese-wall's functional specs (`../chinese-wall/specs`) and permissive
  sources (Mesa's MIT files, FreeBSD, AbyssBSD, public documents), each
  file's licence checked; never from GPL source (Linux, and any GPL or
  LGPL file), which only the wall reads (the owner, 2026-12-01;
  `../chinese-wall/README.md`).
- **Tier 1 programs** are linked against shared libraries in bootfs's
  `lib/` (D124), bound by the process that starts them (linkmap(6)); FDIO
  stays in each program, with the libc.
- **Milestones run in order**, and each puts the next one's dependencies
  in place.
- **Boards.** The Orange Pi 6 Plus (CIX Sky1, D69,
  `docs/boards/orangepi-6-plus/`) is the first and the only test hardware.
  The Orange Pi RV2 (Ky X1 = SpacemiT K1, D51) is rv64's, V6b, and waits
  for the kernel's rv64; the AMD
  tower (`docs/boards/pc-7900x/`) is amd64's, V6c; the Q8B is in V8, whose
  CDSP and Adreno need it.
- **Baselines.** amd64: the 2013 Mac Pro's Ivy Bridge (`-march=ivybridge`:
  AVX, no AVX2 or FMA; D52). arm64: the Q8B's,
  `armv8.2-a+fp16+dotprod+rcpc`, which the CIX Sky1 also meets (D53).
  rv64: RVA22.
- What runs where, and at what level (research to supported), is
  `docs/hardware/` (D66).

## Kernel rules

@docs/kernel/rules.md

## Toolchain pitfalls

These are lifted from todhchai's `CLAUDE.md`, keeping the ones that apply
to code in this tree. The rest come back with the code they concern.

- **Swift 6.4 miscompiles a `throws(E)` closure passed to a `rethrows`
  function** (such as `Array.withUnsafeMutableBytes`) when the caller then
  casts the caught error (`error as? E`). The error comes out corrupt.
  Pass an untyped closure there.
- **Swift Testing's `#expect` and `#require` can't take an expression on a
  `~Copyable` value.** Compute it into a local first.
- **`Set` and `Dictionary` in tier 0 code need libm.** Embedded Swift's
  hashed collections call `ceil`, and tier 0 links without libm. Use
  arrays.
- **No key paths in tier 0 code.** Embedded Swift rejects them, including
  `\.name` passed as a function. Write a closure. Only the Embedded build
  catches this.
- **Tier 0 code has no `weak` or `unowned`**, and has no Synchronization
  `Mutex` on the kernel's targets.
- **Embedded Swift's String has no `contains(String)`.** Compare bytes or
  lines.
- **rv64 code is `lp64` (soft-float).** The toolchain's prebuilt rv64
  Embedded libraries are, and ld.lld won't mix the two ABIs.
- **A value's lifetime ends at its last use, not at the end of its
  scope.** Something that must outlive a wait, such as a channel, needs a
  use after the wait (`_ = consume x`).
- **On arm64, a short String read through a nested function that
  captures a `var` struct came out corrupt.** Its discriminator lost bits
  61 and 62, so the small string was read as a large one and faulted;
  instrumenting the code hid it. Found in the plumber's `Rules.apply`
  (D122), and again in the loader's library check (D124: a soname read
  through a closure into `Array($0.utf8)`). Pass such a value to a static
  function, and read it into a local; for names, compare bytes in loops.
  A third time in devmgr on the Orange Pi 6 Plus: a short String *made*
  in a closure (`cells.map { " \($0)" }` in `DeviceLink.summary`, ` 50`)
  had its top byte 0xe3 read as 0x83, and the concatenation after
  faulted in `getSharedUTF8Start` (FAR `0x0300000000000018`). Build
  short Strings in loops.
- **Swift's `Mutex` spins with `wfe` on arm64.** Its contended path runs
  `wfe` in user mode. Where the machine traps it, the kernel must take it
  as a hint and go on after it, as Athanor's does (`threadTrap`, ESR EC 1).
  A kernel that makes it a fault kills a program only when its lock is
  contended, which depends on timing, so one host passes and another
  doesn't.
- **Generic SIMD conversions don't inline across files.** Load and store
  whole vectors through spans, and convert lanes by hand.
- **A CMake option meant for Swift must be guarded in a target that has
  assembly** (`$<$<COMPILE_LANGUAGE:Swift>:...>`), or clang gets it.
- **Embedded Swift has no text for a value without its own `description`.**
  `"\(x)"` of an enum, struct, array or optional is always `(cannot print
  value in embedded Swift)`, with no warning, and so is an error caught as
  `any Error`. Never compare, store or key by such text: rc's `==` on two
  commands did, so any two were equal and every `while` was endless.
  Synthesized `==` is sound. Print `rawValue` or a `text` property, and
  catch with `do throws(E)`.
- **In Embedded Swift, a protocol extension's method called from another
  module on an `any P` compiles to a bare trap.** Make it a requirement of
  the protocol, or call it on a concrete type.
- **An escaping closure must not capture a `~Copyable` value directly.**
  Swift 6.4 either crashes swift-frontend (`services/cpu`'s `ExitString`,
  declared with `let` and set later) or, for another module's type with a
  deinit, gives the closure's box a destroy function that calls itself, so
  letting go of it never ends. `@frozen` doesn't help. Keep the value in a
  small final class of your own module and capture that.
  `cmake/CheckNoEndlessDestroy.cmake` fails a link that has the second.
- **To Swift, CR LF is one Character.** `split(separator: "\n")` doesn't
  split a QEMU serial console's lines; use `split(whereSeparator:
  \.isNewline)`. Found in V0, in `vx bench`.
