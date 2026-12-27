# M3: System layer

Needs: M2; part B of the linking model ([M0](M00-toolchain.md)) for the last
step only. QEMU arm64 and amd64.

## Goal

A launcher starts and supervises services from manifests; services publish
trees; programs reach them through their own namespace and survive their
restart; the log is readable; programs load shared libraries.

## Scope

| In | Out |
|---|---|
| wire format, interface generator, carriage, dispatcher, queue library | 9P and `gate` (M5) |
| Node protocol, server library (NodeTree), namespaces, `/srv`, bulk rings, watch, reconnect | the volume and `fs` (M9) |
| launch path, startup block, exit record, notes, launcher, supervision library, manifests, minimal `/proc` (`status`, `args`, `ctl`), crash records in memory | install records and volume apps on disk (M5 store, M9 volume) |
| bootfs service; log service | console and input (M10), settings and plumber (M11), time, the rest of `/proc`, stored crash records (M12) |
| heartbeat interface to the watchdog | the remote set's members beyond supervisor, log, `/proc` |
| `ld`, the VectraOS target with the root as its `system`, shared libraries, opening `loadable` images | hot reload (M8) |

## Parts

| Part | Design |
|---|---|
| Wire and carriage | [system §3](../design/system.md); ring [kernel §3.11](../design/kernel.md) |
| Node and namespaces | [system §4, §5](../design/system.md); [services §2.1](../design/services.md) |
| Launch and supervision | [system §7](../design/system.md); [services §3.11](../design/services.md) |
| bootfs | [storage §4.8](../design/storage.md) |
| Loader | [system §11.1 to §11.10](../design/system.md), as amended by M00-2; SPEC §13.1, §13.3 |
| Text records | [system §15](../design/system.md): one lexer |

All services here link statically at first; the remote set stays static
([platform §7.1](../design/platform.md)).

## Order

1. Text lexer; wire encoding and generator, host-tested against the fake `Sys`.
2. Carriage and dispatcher; then Node and NodeTree.
3. bootfs, namespaces, the one launch path.
4. Launcher: manifests, order, ready, restart policy, badges and grant records,
   faults, minimal `/proc`, shutdown order; userboot shrinks to starting it.
5. Reconnection, watch, bulk rings; log service.
6. Heartbeat: launcher to kernel watchdog gate ([platform §4.5](../design/platform.md)).
7. `ld` and libraries (needs part B: the first library build already uses
   replaceable code generation). Then dynamic becomes the default for programs
   outside the remote set: they get a `main` and are loaded with the root.
   Opening `loadable` images needs SPEC §13.4 (part C); if it is late it moves
   to M8.

Steps 1 to 6 are what M4 and M5 need. Step 7 may run beside M4.

## Interfaces others rely on

- Protocol definition and generator; schema hash.
- Node ops, error enum, rights; server library: every service and driver tree.
- Queue library's event slots and SQ/CQ slot header: M4 port kit.
- Manifest grammar and `resource` directives (M4 adds the hardware ones).
- Supervision library: M4 devmgr uses it.
- Badge cookie as grant-record id: `net`, `factotum`, `gate` scopes (M5) rest
  on it.
- Loader registry, import tables, library descriptions and records: M8 reload.
  Libraries are built replaceable from the first (SPEC §13.5), though nothing is
  replaced before M8.

## Findings to close

| Area | ids |
|---|---|
| wire, Node, namespace | F-system-01, -02, -03 (Node half), -04, -05, -06, -08, -09, -10, -12, -13, -14, -115, -119 |
| launch | F-system-15, -16, -17, -18, -19, -20, -21, -22, -23 (badge and record shape; store in M5), -24, -25, -26 |
| loader | F-system-105, -120, -121; F-desktop-28, -29 (grant half), -35, -72 |
| services | F-services-14, -37, -38; F-platform-32 (supervisor half) |

## Low-level designs

None is due for this milestone beyond M00-2, which covers the loader.

Notes, no LLD (the design page settles it, or a mistake is cheap to fix):

- **M03-1 Messages and queues**: [system §3](../design/system.md) gives the encoding, attach, events and dispatcher; all ends are rebuilt together. Watch: generator output, the event and SQ/CQ slot header, deferred replies, hostile peer (fuzz).
- **M03-2 Node and namespaces**: [system §4, §5](../design/system.md). Watch: fid lifetime, rights, watch, reconnect and retry, NodeTree bounds.
- **M03-3 Launch and supervision**: [system §7](../design/system.md). Watch: grant handout, badge minting, faults, restart, shutdown, heartbeat.
- **M03-4 Program loader**: merged into M00-2.

## Hardware sessions

None.

## Exit criteria

On both arches:

- The system boots to a launcher running services from manifests; a bad
  manifest stops boot naming file and line.
- A killed service restarts; its client's next side-effect-free batch
  succeeds; the sixth restart in 30 s ends `failed`; a silent dependency holds
  only its users.
- A held read is cancelled and the server drops it. A program cannot reach a
  path it was not handed.
- A faulting program leaves a crash record; `/proc` and the log are readable.
- A hung remote-set member stops the heartbeat (shown in QEMU by the kernel's
  refusal to refresh; reset itself on the board).
- Two programs share one library's text; a mismatched interface hash is
  refused by name by `vestra_start`; thread-locals of a library work in threads
  started before and after its code first runs; a `loadable` image opens and a
  function in it is found (if part C is in).
- Fuzz reports for the decoder, the Node server and the ELF note parser.

## Risks and unknowns

- Part B may be late: only step 7 waits.
- Decoding as non-escaping views and one-generator output lean on `comptime`
  reflection, which is unbuilt.
- No server-side mounts is inferred to suffice ([system](../design/system.md)
  open question 1; its recommendation stands).

## Questions

None.
