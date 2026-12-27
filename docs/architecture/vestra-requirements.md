# What Vestra and vestrac must provide for shared libraries and hot reload

Needed by the loader in [system §11](../design/system.md) (owner decision,
2026-12-27). Scheduled by [M0](../milestones/M00-toolchain.md): loading by M3,
reload by M8.
Cites are to `Vestra2/SPEC.md` as read on 2026-12-27.

**Today** (Vestra2, commit `fd03796`, 2026-12-27). Dynamic linking is required
and outside the feature freeze (SPEC §16), which records
[decision 19](open-decisions.md). SPEC §13.1 specifies libraries with a Vestra
interface that load with the program, as *proposed*; §13.2 has the manifest.
Loading at run time and hot reload are in `docs/07-dynamic-linking.md`, a second
draft that is not part of the specification, apart from four decisions it
records as agreed: exact interface match, no unload, one home for a package with
a `static`, and three hot reload rules. `vestrac` checks programs and generates
no code (README). So everything here is still unbuilt.

### docs/07 and system §11

[Decision 33](open-decisions.md): system §11 adopts docs/07's model: exact
interface match through one hash per interface file, one home for each package,
exports as SPEC §13.1 has them, `Image.open` and `find` behind the `Load`
capability, no unload, no load-time code, no migration, and the three hot
reload rules for an image a program opens itself.

**The requirement that overrides part of it.** "Shared libraries and hot reload
are what makes it hackable" (decision 2). Editing a shared library (toolkit,
text, theme, ipc, std where possible) must take effect in running programs
without restarting them. docs/07 has no way to do that: its reloadable image may
have no changeable `static` and may not declare a type it shares, which no
library can meet, so a library "loaded with the program" changes only at the
next start. The owner did not intend that. Where docs/07 conflicts with the
requirement, the requirement wins.

**Changes to ask of Vestra:**

| Subject | docs/07 and SPEC today | VectraOS asks for |
|---|---|---|
| Runtime symbols (`memcpy`, ...; docs/07 §6) | hidden in each image | one set, defined in the root image and imported (V-19) |
| A library loaded with the program (docs/07 §2 table, §7; SPEC §13.1) | never replaced | replaced by **generation** while its users run (V-23 to V-30; [system §11.11](../design/system.md)) |

What VectraOS adds around the model, and asks no change for: a build stamp for
the kernel interface; a dependency DAG in which a module imports no module;
refusal of every initializer (there are no C libraries to run them, decision 3);
the manifest's `loads` and the `push` right over which files can be opened
(system §11.7, decision 18).

The interface hashes are memory-safety checks on mismatched builds, not
versioning: they apply from the first build, while nothing is versioned before
an RC feature freeze (decision 30).

## Library generations: what to hand to the compiler work

This section is complete by itself. Design and reasons:
[system §11.11](../design/system.md). Nothing here is built or reviewed; LLD
M00-2 reviews it.

**The idea.** docs/07 makes hot reload sound by keeping state, shared types and
foreign conformances out of the reloaded image. A library cannot do that. A
generation is made sound the other way: the loader proves that the old and the
new build of a library **agree on everything except opaque bodies and the
values of immutable statics**. Then they are one package with one home, as
copies of one build of a copied package are (SPEC §13.1).

**Kept from docs/07 and SPEC §13.1, unchanged:** one home for each package; one
interface file and hash for each exported package, with an exact match and no
compatible changes; all checks from tables before any code of the image runs;
no unload; no load-time code; eager binding; no interposition; source and
opaque bodies as defined; `Image.open`, `find`, `Load`; the three rules for a
reloadable image.

### What the compiler emits for a library (V-24 to V-27)

These apply to every `kind = "library"` image unless its manifest says
`reload = "never"`. They change code generation, so they are due with the first
library build (part B), not with reload.

| # | Item | Exactly |
|---|---|---|
| V-24 | **Slot calls** | A call to an opaque function of an exported package's interface goes through one pointer-sized slot in a table of the *calling* image, also when caller and callee are in the same image. Such a function is never inlined into its own image and nothing is inferred from its body there (clobbered registers, purity, no-return, stack need): an interface function is opaque to its own image. A suspending one is called by its `@stack(max:)` budget and an ordinary one runs on the worker's stack, as SPEC §13.1 says for another image. Calls to every other function are direct. The value of an `fn`, and each entry of a witness table, is the function's address in its own generation, not a slot. The loader stores to a slot with one atomic word store, and compiled code may load it with a plain load |
| V-25 | **Static slots** | A library reaches each of its own `static`s that is or holds an `Atomic` or `RawCell`, each `@noinit` one, and the accessor of each `@thread_local`, through a loader-filled slot, never by a fixed offset. `addr(decl)` of one in a static initializer is a relocation the loader fills. An immutable `static` is addressed directly inside its image and through a slot from other images |
| V-26 | **Generation record** | A table in the image, written by the compiler, read by the loader and by `vestra build --against`. For each package linked into the image, exported or not: (a) **declarations**: every struct, enum, union, protocol and capability at any visibility, local ones included, as qualified name and a hash of its resolved definition: kind, generic parameters and bounds, fields or cases with names, types, offsets and tags, size, alignment, `@repr`, every derived and asserted marker, whether it has a `deinit` and that `deinit`'s promises, a protocol's requirements with signatures and budgets; (b) **statics**: qualified name, hash of the complete type down to layouts (as `find` compares), class (immutable, changeable, `@noinit`, `@thread_local`), hash of the initial value, and a flag if the type can hold code (`fn`, a closure, a witness table); (c) **class**: *trusted* if the package contains anything `vestra audit --unsafe` lists (a discharge of `RawMemory`, `Mmio`, `Asm` or `Extern`, or an `@asserted` marker, in an opaque or a source body), else *plain*, with the manifest's `reload` and `epoch`; (d) the conformances it lists (SPEC §13.1) |
| V-27 | **Manifest keys** | On a library `[[image]]`: `reload = "live"` (default) or `"never"` (direct calls and addresses, replaced only by restart). On a package: `reload = "asserted"` and `epoch = N` (default 0), meaningful only if the package is trusted. An assertion is listed by `vestra audit --unsafe` beside the discharges it covers |

### What the loader checks (not the compiler; listed so the two agree)

A new generation has the same image name, package list, compiler, target,
features, options and stack factor. Then, against what the process runs:

| | Check |
|---|---|
| G1 | the interface hash of every exported package is equal |
| G2 | every declaration name seen in any earlier generation in this process has the same definition hash; new names are free |
| G3 | every static name seen before has the same type hash and class. Changeable, `@noinit` and `@thread_local` ones are bound to the storage they have; immutable ones are per generation; a new `@thread_local` is refused |
| G4 | listed conformances are unchanged, apart from those of new types |
| G5 | a trusted package is replaced only with `reload = "asserted"` and an unchanged `epoch` ([question 44](open-decisions.md)) |

Then it maps the image, binds it, publishes it, and stores the new addresses in
the slots of every mapped image, retired generations included.

### What the specification must say (V-23, V-28)

| Where | Today | Change |
|---|---|---|
| SPEC §13.1 "One home for each package" | "A package is in exactly one image, its home, with its `static`s" | add: a target's loader may replace a library by a generation; generations of one library are one home, and a changeable `static` has one storage across them |
| SPEC §4.3 "exactly one definition" | "Between images with a Vestra interface, a `static` is in one of them" | add: an immutable `static` of a replaceable library has one definition in each generation, so its address and value may differ between generations; every other `static` has one storage for the life of the program |
| SPEC §13.1 "Loading", addresses | "Every other function and every `static` has one [address]" | add: a function, a witness table and an immutable `static` of a replaceable library have one address in each generation. `==` on two `fn`s of the same function may be false across generations. Nothing may rely on such an address for identity |
| SPEC §13.1 "Loading", "never unloaded" | stands | add: nor is a retired generation |
| SPEC §13.1 "Source and opaque bodies" | budgets and worker stack for calls into another image | add V-24's sentence: in a replaceable library the same holds for its own interface functions |
| SPEC §13.1 aim | "a set of images that loads behaves as one program linked from the same sources would" | add: after a generation is taken, as a program in which each call to an opaque interface function runs the old or the new body, and all other code is unchanged |
| SPEC §15 preamble | assumes interface files and hashes are what the compiler wrote | add: and generation records; and that a trusted package marked `reload = "asserted"` keeps, in every generation with the same `epoch`, every property of its private data and of the addresses it compares that its unchecked code relies on, with old and new bodies interleaved in any order the old code alone allowed |
| SPEC §12.1 obligations of a discharge | closed list | add: a discharge in package P may not rely on what the opaque bodies of a *plain* package do staying the same while the program runs |
| SPEC §13.2 | `kind`, `exports`, `copies`, `uses` | add the keys of V-27; `kind` gains `"loadable"` and `"reloadable"` (docs/07 §10) |
| SPEC §16 "Dynamic linking: the last part" | names run-time loading and hot reload of a host's image | add generations of a library as the third part |

### What docs/07 must change

| docs/07 | Change |
|---|---|
| §1 "In short", last bullet | add: a library may be replaced by a generation; nothing is unloaded |
| §2 table, "System libraries shared by the programs of one OS build" | "Loaded: with the program" stays; add "replaced by generation while it runs", step 3 |
| §3 "What it costs" | add: calls to a library's own interface functions go through slots (V-24); an edit to a generic body is an interface change and never reloads live |
| §7 title and text | keep the three rules for an image the program opens. Add a second part, "Generations of a library", with G1 to G5, the binding of statics to old storage, the rebinding of slots, and the plain and trusted classes. The sentence "That puts one package in two images, which §13.1 of the specification forbids" becomes: for a module, hence the three rules; for a library, hence G1 to G4, under which the two are one package |
| §7 "VectraOS also lets an image migrate" | stays: there is still no migration, and a layout change is refused |
| §8 `@thread_local` row | add: a generation keeps its thread-locals in the same storage and may not add one |
| §8 "On existing systems" | add: generations need a loader that owns the slots. Under the loaders of Linux, macOS and Windows a library is not replaced; say so, or give the entry stub a rebindable table later |
| §9 "Accepting harmless differences" | stays left out ([question 45](open-decisions.md)); add that it is what stops an added `public` function or an edited generic body from reloading live |
| §10 | add V-24 to V-27 under toolchain and manifest |
| §12 Decided | 1 to 4 stand; 4 applies to images opened at run time. Add 5: libraries reload by generation, required by VectraOS |

### Tooling (V-29, V-30)

| # | Item | Exactly |
|---|---|---|
| V-29 | `vestra build --against <image>` | compares the new image's interface files and generation record with an earlier build's and prints what a loader would refuse and why, by name: `ui.Node: field added`, `ui.cache: static changed type`, `ui.measure[T]: generic body changed (interface)`. Deterministic output, so `vx reload` can decide before it sends anything |
| V-30 | `vestra audit --reload` | for each package: plain or trusted and why; statics and types that can hold code; `const`s that an immutable `static` would let change live; opaque interface functions that are called often from inside their own image (slot cost) |

### To be proved or tested before this is relied on

- That G1 and G2 together cover every type whose values a later generation's
  code can meet. Types without a name are the doubt: a closure's own type and
  the hidden type of a `some` result. The claim is that each is either in the
  interface (then G1 covers its layout) or unreachable from another generation
  except through an `fn`, a `dyn` view or a generic instance, all of which carry
  their own generation's code. If that fails, such types go into V-26 (a).
- That no §15 guarantee other than memory safety is weakened by two bodies of
  one function being live: linear consumption, exclusivity and `@nopanic` are
  per body against an unchanged signature, so the expectation is no.
- That definition hashes are equal for equal source on every build (also asked
  of interface hashes, below).
- What V-24 costs: every internal call to a `public` function is indirect and
  never inlined. Measure on the toolkit; `reload = "never"` and a private twin
  of a hot function are the escapes.

**What stays impossible**, by this design and by any that keeps old code and
data in place: changing the layout of a type that has live values; changing a
static's type; changing a signature or a generic or inlined body without
rebuilding and restarting the users; replacing the root or `main`. Each is
refused with its reason.

## Requirements

| # | Need | SPEC today | Recommendation |
|---|---|---|---|
| V-01 | A linking model: images, imports, what is shared | open (§16, §4.3) | Specify one: images of one or more packages, one home for each; images of one build; no stable ABI |
| V-02 | Position-independent code, ELF `ET_DYN` output, GOT/PLT, and TLS in images loaded with the program | silent; §13 names no output kinds | `vestra build` emits root, program, library, loadable and reloadable images; PIC always; no IFUNC, COPY or text relocations; fixture tests against system §11.3 |
| V-03 | A manifest that says what an image is and what it links to | manifest format is open (§16) | Declare kind, the packages it is home to, dynamic dependencies; refuse dependency cycles |
| V-04 | Export control | §13.1: a library's manifest names the packages it exports; their `public` items are the interface; no attribute | Met by the text (docs/07 dropped `@export`). Exporting is not a linkage attribute for §8.4, so modules that `forbid Extern` can be libraries |
| V-05 | One home for each package across images | "exactly one definition ... in every module" within a program (§4.3) | Each package with a `static` has one home; static-free packages may be copied from the same build. Build and loader both refuse a second home |
| V-06 | Generics across libraries | always monomorphized (§7.2); source bodies in the interface (§13.1) | Met by the text. Importers instantiate their own copies, so an edit to such a body changes the hash and never reloads live. Guarantee nothing about addresses. No runtime generic metadata |
| V-07 | Conformance uniqueness across images | a second conformance "is a link error" (§7.3); `@retroactive` allows foreign ones | The build tool checks the whole system; the loader refuses a set carrying a duplicate (compiler lists conformances in image metadata) |
| V-08 | A stable-within-a-build calling convention | Tier V: capabilities as hidden parameters, `throws` as `Result`, `read` by value or pointer by type (§13, §8.1) | Require that it is a function of compiler identity, target and signature only: no choice from whole-program knowledge. Put compiler identity in the stamp |
| V-09 | Interface file and hash; comparing a function's type at load | reflection gives names, types, offsets (§10); no interface file or hash | The compiler writes one interface file and one hash per exported package (§13.1; system §11.4), deterministically; `vestra build --interface` prints it so a refusal can be explained. `find` compares the complete type, down to layouts |
| V-10 | A check that a reloadable image (one a program opens itself) keeps the three rules. Libraries follow V-23 to V-28 instead | none | The compiler refuses a changeable or special `static`, a shared type homed in the image and a conformance for a foreign type, and records what the loader re-checks |
| V-11 | *Dropped* (decision 33): there is no migration, for modules or libraries | – | – |
| V-12 | Typed function lookup | function pointers are Trivial code addresses (§7.3) | `image.find(name)` returns an `fn` whose type the compiler checks (docs/07 §6) |
| V-13 | `@thread_local` across images | per-thread instance, reached only through `access(f)`, never destroyed; a compile error where the target has none (§4.3) | Allowed in the program and images loaded with it; a compile error in loadable and reloadable images. In a replaceable library the accessor goes through a slot (V-25) and a generation adds none. Never allocate on access |
| V-14 | No load-time code | statics are initialized at compile time; "no guard, flag, lazy path or initializer code exists" (§4.3) | Met by the text. Make it binding on output: no init or fini arrays, and the toolchain's runtime adds none |
| V-15 | Link-time constants in statics across images | `addr(decl)` allowed in static initializers (§4.3) | Emit as ordinary data relocations, bound once at load |
| V-16 | Old code and data outlive a reload | `fn`, `StrConst`, static views escape freely (§4.4, §5.4); `dyn` is nonescaping | Nothing needed: no unload, of modules or of retired library generations. If unload is ever wanted, the language would have to prove no code or static pointer escapes; it cannot now |
| V-17 | Fiber stack needs across images | suspending functions' stack need is computed by the compiler; the stack is exactly `stackSize(of:)` with no guard (§12.7) | **Soundness.** A callee in another image that needs more stack than was counted would overflow silently. An opaque interface function that suspends declares `@stack(max:)` and callers count it (§13.1), callers in its own library included (V-24): that is what lets an old frame call a new body. A non-suspending call into another image, or through a slot, runs on the worker's stack |
| V-18 | Promises across images | `@nopanic`, `@without`, `@disjoint`, `@stack` are part of signatures (§8.5, §9.1) | They are part of the interface file and of a found `fn`'s type |
| V-19 | One panic handler and one set of runtime symbols | exactly one `@panic_handler` "at link time" (§9); `memcpy` and others linked weakly (§13) | Define both in the root image and import them everywhere; a library build needs neither. **This differs from docs/07**, which hides runtime symbols in each image. Amend "at link time" to "in a loaded set" |
| V-20 | What a loaded image discharges | `with RawMemory` and friends are source-level; `forbid` is checked at compile time (§8.4, §12.1) | Loading takes `Load` (`Load.trusted() using Extern`). The loader cannot confine a module: it has its host's whole authority. Record each image's discharges in metadata so a host can report or refuse them; treat that as advice, not a boundary |
| V-21 | *Dropped* (decision 33): reload stops no threads or fibers, so the runtime need not register them | – | – |
| V-22 | Debug information per image | silent | Line tables and frame pointers in every image, so breakpoints and traces name generations |
| V-23 | Libraries replaced by generation | a library loaded with the program is never replaced (§13.1, docs/07 §7) | Specify generations as above: SPEC and docs/07 text |
| V-24 | Slot calls to a library's interface functions, from its own image too | "one pointer in a table that is read-only after loading" (docs/07 §6), other images only | As above. The table is written again by the loader when a generation is taken |
| V-25 | A library's changeable statics and thread-local accessors through slots | fixed storage in the image | As above |
| V-26 | Generation record | none | As above |
| V-27 | Manifest: `reload`, `epoch` | §13.2 has neither | As above |
| V-28 | SPEC wording: addresses per generation, the §15 and §12.1 assumptions | one address (§13.1) | As above |
| V-29 | `vestra build --against` | none | As above |
| V-30 | `vestra audit --reload` | none | As above |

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

V-01 and V-23 (specify), then V-02 to V-09, V-13 to V-15, V-19 and **V-24 to
V-27**: enough for shared libraries, built from the first so that they can be
replaced later without another code generator change. Then V-10, V-12, V-17,
V-18, V-20, V-22 and V-28 to V-30: enough for loading at run time and for hot
reload of modules and libraries.
