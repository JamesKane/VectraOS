# What Vestra and vestrac must provide for shared libraries and hot reload

Needed by the loader in [system §11](../design/system.md) (owner decision,
2026-12-27). Scheduled by [M0](../milestones/M00-toolchain.md): loading by M3,
reload by M8.
Cites are to `Vestra2/SPEC.md` as read on 2026-12-27.

**Today** (Vestra2, commit `6cd686f`, 2026-12-27). SPEC §16 now *requires*
dynamic linking ("Building and loading dynamic libraries is a core feature") and
puts it outside the feature freeze, which records
[decision 19](open-decisions.md). SPEC does not design it: "until it is,
everything here speaks of one program linked as a whole".
`docs/07-dynamic-linking.md`, a second draft, is committed. It says it is a
proposal and not part of the specification, apart from four decisions it records
as agreed: exact interface match, no unload, one home for a package with a
`static`, and three hot reload rules. `vestrac` checks programs and generates no
code (README). So everything here is still unbuilt.

### docs/07 and system §11

[Decision 33](open-decisions.md): system §11 adopts docs/07's model: exact
interface match through one hash per interface file, one home for each package,
explicit `@export`, `Image.open` and `find` behind the `Load` capability, no
unload, and its three hot reload rules, with no migration, no carried statics
and no `@thread_local` in a loaded image.

**Changes to ask of Vestra:**

| Subject | docs/07 | VectraOS asks for |
|---|---|---|
| Runtime symbols (`memcpy`, ...; docs/07 §6) | hidden in each image | one set, defined in the root image and imported (V-19) |

What VectraOS adds around the model, and asks no change for: a build stamp for
the kernel interface; a dependency DAG in which a module imports no module;
refusal of every initializer (there are no C libraries to run them, decision 3);
the manifest's `loads` and the `push` right over which files can be opened
(system §11.7, decision 18).

The interface hashes are memory-safety checks on mismatched builds, not
versioning: they apply from the first build, while nothing is versioned before
an RC feature freeze (decision 30).

## Requirements

| # | Need | SPEC today | Recommendation |
|---|---|---|---|
| V-01 | A linking model: images, imports, what is shared | open (§16, §4.3) | Specify one: images of one or more packages, one home for each; images of one build; no stable ABI |
| V-02 | Position-independent code, ELF `ET_DYN` output, GOT/PLT, and TLS in images loaded with the program | silent; §13 names no output kinds | `vestra build` emits root, program, library, loadable and reloadable images; PIC always; no IFUNC, COPY or text relocations; fixture tests against system §11.3 |
| V-03 | A manifest that says what an image is and what it links to | manifest format is open (§16) | Declare kind, the packages it is home to, dynamic dependencies; refuse dependency cycles |
| V-04 | Export control | `public`/`package`/`internal`/`private` (§6.1); `@visibility` needs `Extern` (§12.3, §8.4) | Explicit `@export` (docs/07 §3); it is not a linkage attribute for §8.4, so modules that `forbid Extern` can be libraries. Other bodies are opaque |
| V-05 | One home for each package across images | "exactly one definition ... in every module" within a program (§4.3) | Each package with a `static` has one home; static-free packages may be copied from the same build. Build and loader both refuse a second home |
| V-06 | Generics across libraries | always monomorphized (§7.2) | Exported generic, `comptime`, default and `@inline(.always)` bodies go into the interface as source; importers instantiate their own copies. Guarantee nothing about addresses. No runtime generic metadata |
| V-07 | Conformance uniqueness across images | a second conformance "is a link error" (§7.3); `@retroactive` allows foreign ones | The build tool checks the whole system; the loader refuses a set carrying a duplicate (compiler lists conformances in image metadata) |
| V-08 | A stable-within-a-build calling convention | Tier V: capabilities as hidden parameters, `throws` as `Result`, `read` by value or pointer by type (§13, §8.1) | Require that it is a function of compiler identity, target and signature only: no choice from whole-program knowledge. Put compiler identity in the stamp |
| V-09 | Interface file and hash; comparing a function's type at load | reflection gives names, types, offsets (§10); no interface file or hash | The compiler writes one interface file and one hash per image, per system §11.4, deterministically; `vestra build --interface` prints it so a refusal can be explained. `find` compares the complete type, down to layouts |
| V-10 | A check that a reloadable image keeps the three rules (was: a table of persistent statics, dropped by decision 33) | none | The compiler refuses a changeable or special `static`, a shared type homed in the image and a conformance for a foreign type, and records what the loader re-checks |
| V-11 | *Dropped* (decision 33): there is no migration | – | – |
| V-12 | Typed function lookup | function pointers are Trivial code addresses (§7.3) | `image.find(name)` returns an `fn` whose type the compiler checks (docs/07 §6) |
| V-13 | `@thread_local` across images | per-thread instance, reached only through `access(f)`, never destroyed; a compile error where the target has none (§4.3) | Allowed in the program and images loaded with it; a compile error in loadable and reloadable images. Never allocate on access |
| V-14 | No load-time code | statics are initialized at compile time; "no guard, flag, lazy path or initializer code exists" (§4.3) | Met by the text. Make it binding on output: no init or fini arrays, and the toolchain's runtime adds none |
| V-15 | Link-time constants in statics across images | `addr(decl)` allowed in static initializers (§4.3) | Emit as ordinary data relocations, bound once at load |
| V-16 | Old code and data outlive a reload | `fn`, `StrConst`, static views escape freely (§4.4, §5.4); `dyn` is nonescaping | Nothing needed: no unload. If unload is ever wanted, the language would have to prove no code or static pointer escapes; it cannot now |
| V-17 | Fiber stack needs across images | suspending functions' stack need is computed by the compiler; the stack is exactly `stackSize(of:)` with no guard (§12.7) | **Soundness.** A callee in another image that needs more stack than was counted would overflow silently. An exported suspending function declares `@stack(max:)` and callers count it (docs/07 §3). Also check how the fiber reserve treats non-suspending calls into another image |
| V-18 | Promises across images | `@nopanic`, `@without`, `@disjoint`, `@stack` are part of signatures (§8.5, §9.1) | They are part of the interface file and of a found `fn`'s type |
| V-19 | One panic handler and one set of runtime symbols | exactly one `@panic_handler` "at link time" (§9); `memcpy` and others linked weakly (§13) | Define both in the root image and import them everywhere; a library build needs neither. **This differs from docs/07**, which hides runtime symbols in each image. Amend "at link time" to "in a loaded set" |
| V-20 | What a loaded image discharges | `with RawMemory` and friends are source-level; `forbid` is checked at compile time (§8.4, §12.1) | Loading takes `Load` (`Load.trusted() using Extern`). The loader cannot confine a module: it has its host's whole authority. Record each image's discharges in metadata so a host can report or refuse them; treat that as advice, not a boundary |
| V-21 | *Dropped* (decision 33): reload stops no threads or fibers, so the runtime need not register them | – | – |
| V-22 | Debug information per image | silent | Line tables and frame pointers in every image, so breakpoints and traces name generations |

## Unknown

- Whether the Law of Exclusivity or any §15 guarantee assumes whole-program
  compilation. Not checked. The core calculus does not cover separate images.
- Whether an interface file, `some` in generic exports and closure types
  included, hashes the same from the same source on every build.
- How much cross-image calls cost, with hidden capability parameters through
  a GOT. Measure before tuning.
- Whether `lld` output from vestrac needs anything system §11.3 refuses.
- When any of this could exist: there is no code generator to build on yet.

## Order

V-01 (specify), then V-02 to V-09, V-13 to V-15 and V-19: enough for shared
libraries. Then V-10, V-12, V-17, V-18, V-20, V-22: enough for loading at run
time and hot reload.
