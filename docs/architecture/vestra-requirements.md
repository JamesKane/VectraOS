# Vestra and VectraOS: shared libraries and hot reload

What the loader in [system §11](../design/system.md) gets from the compiler,
what it owes in return, and what is still wished for. The text is
`Vestra2/SPEC.md` §13 to §13.5, §15 and §16, read 2026-12-27;
`docs/07-dynamic-linking.md` there gives reasons, and SPEC wins where they
differ.

**State.** Specified, **not implemented**: `vestrac` checks programs and
generates no code. The latest wording of §13.1 and §13.3 to §13.5 is
**unreviewed** (SPEC §16).

## What Vestra now provides

| Provided | SPEC |
|---|---|
| dynamic libraries with a Vestra interface: exports, interface files and hashes, one home for each package, copied packages, conformance checks, no load-time code, no unload | §13.1 |
| the record of each image and the start function `vestra_start`, which makes the checks before `main` | §13.1 |
| the manifest: image kinds, `exports`, `uses`, `copies`, `replaceable` | §13.2 |
| a system of one's own: the target's `system`, `guard-size`, `thread-local`; `vestra build --relocations`; `--runtime-symbols` (the symbols are hidden in each image) | §13, §13.3 |
| loading while running: kind `loadable` with no state of its own, `host`, `entries`; the package `image` with `Load`, `Image.check`, `adopt`, `find` (and `open` on known systems only) | §13.4 |
| replacing libraries: `replaceable-libraries`, calls and lasting `static`s through import tables, the description of every package, `Image.describe`, `compare`, `replaced` | §13.5 |
| `vestra audit`, listing unsafe code and `capability struct`s | §13, §13.5 |

**Code generation is needed from the first library build.** The VectraOS target
sets `replaceable-libraries = true`, so every library is compiled as §13.5 says
and carries its description, though nothing is replaced before M8
([M0](../milestones/M00-toolchain.md)).

## What VectraOS still owes it

| Owed | SPEC | Where |
|---|---|---|
| `vestra_start` called once, on a guarded stack, after all is mapped, relocated and bound; no code of the program or a Vestra library before; no image unmapped while the program runs | §13.3 (1) | system §11.2, §11.10 |
| ELF shared objects, the listed relocations, no initializers | §13.3 (2) | §11.3 |
| each thread's thread-local blocks before Vestra code runs on it | §13.3 (3) | §11.5 |
| the root's `@panic_handler`, the only one in a program loaded with it | §13.3 (4) | §11.1 |
| a rule for other threads when `vestra_start` returns: the process ends | §13.3 (5) | §11.2 |
| a new generation compared with **every** earlier one | §13.5 (1) | §11.11 step 1 |
| generations mapped and relocated beside each other, words bound to the first or the newest generation, no new thread-local block | §13.5 (2) | step 2 |
| every processor sees new code and data before the first word changes; each word one atomic store; nothing but table words changed | §13.5 (3) | steps 2 and 3 |
| `adopt` binds in the same way and does not run while words change; `replaced` called afterwards | §13.5 (5) | §11.8, §11.11 |
| generations taken only with `Load`, and only where the author's word is accepted: reloading is that word (decision 44) | §13.5 (6) | §11.9 |
| its own open function, written with `check` and `adopt`, with what `adopt`'s caller promises | §13.4 | §11.8 |

SPEC §15 counts on the system doing all of §13.3, and §13.5's word from the
author. A replacement without that word is outside the guarantees.

## Remaining wishes

None blocks a design. Each is for the compiler team when it next opens §13.

| # | Wish | Why |
|---|---|---|
| V-09 | The same source and build settings give the same hashes and descriptions every time | a spurious difference refuses a good build; not stated in SPEC |
| V-22 | Line tables and frame pointers in every image, naming the build | breakpoints and traces across generations |
| V-31 | `compare` names the type, `static` or item that differs, in a form a tool can count, not only the package | `vx` reports and counts refusals by reason (decision 45); `LoadError` holds a package name |
| V-32 | Say that `describe` and `compare` work in a hosted program on files of another target | `vx` checks on the host before it sends |
| V-33 | Say whether a removed or re-signed private function may be replaced. §13.5's first paragraph allows only private items that are new; `compare`'s rules do not look at functions | system §11.11 follows `compare` |
| V-34 | What calls through the import table cost on the toolkit, measured | every internal call to an interface function is indirect and not inlined |
| – | Added `public` items and edits to generic or inlined bodies taken live | decision 45: restart for now; the owner takes it back once `vx`'s counts show how often it gets in the way |

## Unknown

- Whether `lld` output from `vestrac` needs anything system §11.3 refuses.
- How much cross-image calls cost, with hidden capability parameters through a
  GOT.
- When any of this exists: there is no code generator to build on yet.
