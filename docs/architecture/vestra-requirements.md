# What Vestra and vestrac must provide for shared libraries and hot reload

Needed by the loader in [system §11](../design/system.md) (owner decision,
2026-12-27). Part of the **Vestra readiness** step ([overview.md](overview.md)).
Cites are to `Vestra2/SPEC.md` as read on 2026-12-27.

**Today.** Vestra has no linking model: "**Dynamic linking**, and what
separately loaded images share (§4.3)" is open (§16), and §4.3 says sharing is
"a matter for a dynamic-linking model, which this specification does not yet
have". The specification is under a feature freeze (§16). `vestrac` checks
programs and generates no code (README). So everything here is unbuilt, and
adding it is an exception to that freeze, which the owner has granted ([decision 19](open-decisions.md)); SPEC.md itself does not yet record it.

The interface hashes and type fingerprints below are memory-safety checks on
mismatched builds, not versioning: they apply from the first build, while
nothing is versioned before an RC feature freeze (decision 30).

## Requirements

| # | Need | SPEC today | Recommendation |
|---|---|---|---|
| V-01 | A linking model: images, imports, what is shared | open (§16, §4.3) | Specify one: one package = one image; images of one build; no stable ABI |
| V-02 | Position-independent code, ELF `ET_DYN` output, GOT/PLT, and a TLS model that works in a loaded image | silent; §13 names no output kinds | `vestra build` emits root, program, library and module; PIC always; no IFUNC, COPY or text relocations; fixture tests against system §11.3 |
| V-03 | A manifest that says what an image is and what it links to | manifest format is open (§16) | Declare kind, library dependencies, module entry type; refuse dependency cycles |
| V-04 | Export control | `public`/`package`/`internal`/`private` (§6.1); `@visibility` needs `Extern` (§12.3, §8.4) | Export is derived from `public`; hidden otherwise. No attribute needed, so modules that `forbid Extern` can be libraries. The compiler also exports what its inlined and monomorphized code reaches |
| V-05 | One definition of each `static` across images | "exactly one definition ... in every module" within a program (§4.3) | Extend the rule to a loaded set. Every access to a mutable static goes through the GOT in reloadable images, **including from its own image**, or carried statics cannot work |
| V-06 | Generics across libraries | always monomorphized (§7.2) | Ship an interface file with generic and inlinable bodies; importers instantiate their own copies. Allow duplicates; guarantee nothing about their addresses. No runtime generic metadata |
| V-07 | Conformance uniqueness across images | a second conformance "is a link error" (§7.3); `@retroactive` allows foreign ones | The build tool checks the whole system; the loader refuses a set carrying a duplicate (compiler lists conformances in image metadata) |
| V-08 | A stable-within-a-build calling convention | Tier V: capabilities as hidden parameters, `throws` as `Result`, `read` by value or pointer by type (§13, §8.1) | Require that it is a function of compiler identity, target and signature only: no choice from whole-program knowledge. Put compiler identity in the stamp |
| V-09 | Interface hash and recursive type fingerprints | reflection gives names, types, offsets (§10); no fingerprint, no `comptime` hash of a type | The compiler emits both, per system §11.4, deterministically, into a note; `vestra build --interface` prints them so a refusal can be explained. Also expose a type's fingerprint at `comptime` |
| V-10 | Persistent statics the loader can find | `static` holds immutable values, `Atomic`, `RawCell` and aggregates (§4.3) | Emit a table: qualified name, address, size, fingerprint, interior-mutable or not, holds-code, holds-opaque-pointer. "Interior-mutable" is the carry-over test, and follows from the type |
| V-11 | Migration between two layouts of one type | none | No language feature if `StateV1` is an ordinary type: the compiler records the fingerprint of `migrate`'s parameter and the loader matches it. Needs `migrate` to be found by a name convention or manifest entry, and a way to say which static it migrates |
| V-12 | Typed module entry without string lookup | function pointers are Trivial code addresses (§7.3) | The entry table is an ordinary struct of `fn` fields in an immutable static; `load[E]` needs a compiler-known fingerprint of `E` (V-09) |
| V-13 | `@thread_local` across images | per-thread instance, reached only through `access(f)`, never destroyed; a compile error where the target has none (§4.3) | The `access` form leaves the model free. Emit module-and-offset access per system §11.5; declare TLS in image metadata. Never allocate on access |
| V-14 | No load-time code | statics are initialized at compile time; "no guard, flag, lazy path or initializer code exists" (§4.3) | Met by the text. Make it binding on output: no init or fini arrays, and the toolchain's runtime adds none |
| V-15 | Link-time constants in statics across images | `addr(decl)` allowed in static initializers (§4.3) | Emit as ordinary data relocations. In a mutable static the loader never rewrites them (system §11.11), so a carried static keeps pointing at old code or old data; say so |
| V-16 | Old code and data outlive a reload | `fn`, `StrConst`, static views escape freely (§4.4, §5.4); `dyn` is nonescaping | Nothing needed: no unload. If unload is ever wanted, the language would have to prove no code or static pointer escapes; it cannot now |
| V-17 | Fiber stack needs across images | suspending functions' stack need is computed by the compiler; the stack is exactly `stackSize(of:)` with no guard (§12.7) | **Soundness.** A replaced callee that needs more stack would overflow silently. Put each exported suspending function's need in its interface and record it at the import; the loader refuses growth (system §11.11 check 6). Better: leave slack declared by `@stack(max:)` on exports, so ordinary edits still reload. Also check how the fiber reserve treats non-suspending calls into another image |
| V-18 | Promises across images | `@nopanic`, `@without`, `@disjoint`, `@stack` are part of signatures (§8.5, §9.1) | Include them in the interface hash, so a reload cannot weaken one |
| V-19 | One panic handler and one set of runtime symbols | exactly one `@panic_handler` "at link time" (§9); `memcpy` and others linked weakly (§13) | Define them in the root image and import them everywhere; a library build needs neither. Amend "at link time" to "in a loaded set" |
| V-20 | What a loaded image discharges | `with RawMemory` and friends are source-level; `forbid` is checked at compile time (§8.4, §12.1) | The loader cannot enforce it: a module has its host's whole authority. Record each image's discharges in metadata so a host can report or refuse them; treat that as advice, not a boundary |
| V-21 | Runtime knowledge of threads and fibers | fibers, scheduling and threads are library code (§12.6, §12.7); `Fiber.start` is under `RawMemory` | The standard thread and fiber libraries register entry points with the root, so quiescence can be checked. A program that starts fibers by hand is not reloadable past them |
| V-22 | Debug information per image | silent | Line tables and frame pointers in every image, so breakpoints follow a reload and traces name generations |

## Unknown

- Whether the Law of Exclusivity or any §15 guarantee assumes whole-program
  compilation. Not checked. The core calculus does not cover separate images.
- Whether carrying a `static` to new code breaks a proof obligation of an
  `@asserted` type whose invariants changed with its methods but not its
  layout. It can: a fingerprint sees layout, not meaning. That is the
  developer's risk and `vx reload` should say which statics were carried.
- Whether `some P` and closure types, which have no written name, fingerprint
  stably across builds.
- How much cross-image calls cost, with hidden capability parameters through
  a GOT. Measure before tuning.
- Whether `lld` output from vestrac needs anything system §11.3 refuses.
- When any of this could exist: there is no code generator to build on yet.

## Order

V-01 (decide and specify), then V-02 to V-05 and V-08, V-14, V-19: enough for
shared libraries. Then V-09 to V-13, V-17, V-18, V-21: enough for hot reload.
V-06 and V-07 come with the first library that exports a generic.
