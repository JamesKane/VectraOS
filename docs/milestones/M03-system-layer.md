# M3: System layer

Needs: M2. QEMU arm64 and amd64.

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
| `ld`, shared libraries, plugins (`dlopen`) | replacing pushed images on a running machine (M8) |

Added by the owner (2026-12-28), and owed at this and every later exit: the
website update and the `vx telemetry` tool for its codebase section
([working rules](README.md#working-rules)).

## Parts

| Part | Design |
|---|---|
| Wire and carriage | [system §3](../design/system.md); ring [kernel §3.11](../design/kernel.md) |
| Node and namespaces | [system §4, §5](../design/system.md); [services §2.1](../design/services.md) |
| Launch and supervision | [system §7](../design/system.md); [services §3.11](../design/services.md) |
| bootfs | [storage §4.8](../design/storage.md) |
| Loader | [system §11.1 to §11.8](../design/system.md) |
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
7. `ld`, libraries and `dlopen`. Then dynamic becomes the default for programs
   outside the remote set.

Steps 1 to 6 are what M4 and M5 need. Step 7 may run beside M4.

## Interfaces others rely on

- Protocol definition and generator; schema hash.
- Node ops, error enum, rights; server library: every service and driver tree.
- Queue library's event slots and SQ/CQ slot header: M4 port kit.
- Manifest grammar and `resource` directives (M4 adds the hardware ones).
- Supervision library: M4 devmgr uses it.
- Badge cookie as grant-record id: `net`, `factotum`, `gate` scopes (M5) rest
  on it.

## Findings to close

| Area | ids |
|---|---|
| wire, Node, namespace | F-system-01, -02, -03 (Node half), -04, -05, -06, -08, -09, -10, -12, -13, -14, -115, -119 |
| launch | F-system-15, -16, -17, -18, -19, -20, -21, -22, -23 (badge and record shape; store in M5), -24, -25, -26 |
| loader | F-system-105, -120, -121; F-desktop-28, -29 (grant half), -35, -72 |
| services | F-services-14, -37, -38; F-platform-32 (supervisor half) |

## Low-level designs

None is due for this milestone.

Notes, no LLD (the design page settles it, or a mistake is cheap to fix):

- **M03-1 Messages and queues**: [system §3](../design/system.md) gives the encoding, attach, events and dispatcher; all ends are rebuilt together. Watch: generator output, the event and SQ/CQ slot header, deferred replies, hostile peer (fuzz).
- **M03-2 Node and namespaces**: [system §4, §5](../design/system.md). Watch: fid lifetime, rights, watch, reconnect and retry, NodeTree bounds.
- **M03-3 Launch and supervision**: [system §7](../design/system.md). Watch: grant handout, badge minting, faults, restart, shutdown, heartbeat.
- **M03-4 Program loader**: [system §11](../design/system.md). Watch: relocation list, checks before anything runs, initializer order, TLS across `dlopen`, fuzzed input.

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
  refused by name; thread-locals of a library work in threads started before
  and after a `dlopen`; a plugin opens and a function in it is found.
- Fuzz reports for the decoder, the Node server and the ELF note parser.

## Risks and unknowns

- Views into decoded messages are not checked by the compiler; debug builds poison them after the handler returns.
- No server-side mounts is inferred to suffice ([system](../design/system.md)
  open question 1; its recommendation stands).

## Questions

None.

## Results

Shown in QEMU 11.2 on arm64 (`virt`, GICv3, Cortex-A76) and amd64 (`q35`, Ivy
Bridge), 4 cores, 2026-12-28.

| Exit criterion | Shown by |
|---|---|
| boots to a launcher running services from manifests; a bad manifest names file and line | the `boot` and `bad-manifest` scenarios (`tests/m3/scenarios`), run by `./vx boot` |
| restart and retry, sixth restart `failed`, a silent dependency holds only its users | the `supervision` scenario |
| a held read cancelled and dropped by the server | `tests/m3/node/test_held.c`, `tests/m3/session`, `tests/m3/ns` |
| no path that was not handed out | `tests/m3/ns`; `launcher.namespace-confined` |
| crash record; `/proc` and the log readable | the `supervision` and `boot` scenarios |
| a hung remote-set member stops the heartbeat | the `hung` scenario: the kernel's refusal to refresh. The reset itself needs the board |
| shared library text, interface hash refused by name, thread-locals across `dlopen`, plugins | `tests/m3/dl-test` |
| fuzz reports | [decoder](reports/M03-wire-decoder-fuzz.md), [Node server](reports/M03-node-server-fuzz.md), [ELF](reports/M03-elf-parser-fuzz.md); the manifest parser has `tools/fuzz-manifest.sh` |

Loader budgets, emulated (arm64 / amd64): `dl.bind_toolkit` 747 / 529 µs
against 3 ms, `dl.private_per_process` 32 KiB. No toolkit exists, so both
measure the loader test with `liburt`. `kernel.ipc_rtt` 86 / 97 µs (M2:
81 / 77; the amd64 rise is unexplained, and emulated). `size.kernel`
(release) 138 / 146 KiB against 800 KiB.

All of `./vx test`, `check`, `boot`, `boot --slots`, `--release`, `--control`
and `repro` pass, and 30 of 30 boots per arch. After the review's fixes the
decoder, Node server, manifest and ELF fuzzers ran again (300 s each; 196M,
1.5M, 27M and 10M inputs) with no findings.

### Changed while building

Each is written in the design it changes.

- The launcher pushes grant records to a server; a restarted server does not
  ask for them (system §5.1).
- A hardware service that fails to start is retried and then `failed`, with no
  reset; a fault after it has run still resets (owner, system §7.3).
- Programs outside the remote set now link dynamically by default.
- A new operation, `heartbeat`, held by an authority only the launcher gets
  (M01-1, kernel §4.5).
- A review of the isolation-critical code found ten defects, among them three
  ways for another program to crash or stall the launcher or a server. All are
  fixed.

### Findings

Closed as listed under "Findings to close", with these limits:

| ids | Limit |
|---|---|
| F-system-13 | unclosed bulk writes report their error at close; there is no linear file type |
| F-system-19 | stdio handles are in the startup block; `posix_spawn` and fdio are not in v1 |
| F-system-23, F-desktop-29 | the badge and grant halves; the store is M5 |
| F-system-115 | the lexer and the manifest grammar; no second grammar exists yet |
| F-system-119 | about the original language's strings; does not apply to C |
| F-system-121 | answered by refusing duplicate exports and copy relocations |
| F-services-37 | `/proc`'s narrower `own` scope waits for jobs |
| F-services-38 | one crash writer, records in memory; a kernel panic record is not yet turned into a crash record (stored records, M12) |

### Not shown, and not built

- Per-client services: the launcher stops the boot on `export per-client`.
- The launcher handles faults and `/proc` only for services and for children
  their parent registers; an unregistered child that faults ends with a fault
  code and no record.
- The loops bounded after the review against a peer that never stops producing
  have no test.
