# M4: Drivers and isolation

Needs: M3 steps 1 to 6. QEMU arm64 (`iommu=smmuv3`) and amd64.

## Goal

devmgr finds devices, hands each driver only its own registers, interrupts and
DMA, and takes them back; virtio network and block work behind it, confined by
the SMMU on arm64.

## Scope

| In | Out |
|---|---|
| lease, Window, Line, Stream, Trap, ports (amd64), quiesce list, contiguous memory | warm boot (M5) |
| SMMUv3 backend; MSI through ITS and LAPIC; wired lines | an amd64 IOMMU (decision 28): its devices show `unconfined` |
| devmgr, matching, grants, lifecycle, supervision, device tree and events | devicetree |
| provider-claim mechanism for power, clock and reset: typed claims, reference counts, release on consumer death | the providers and policy: NIC's in M6 if it needs one, display's and USB's in M10, the rest in M12 |
| trace hand-out and machine-wide pressure lease rights ([M1](M01-boot-kernel.md), [M2](M02-ipc-objects.md)) | |
| user-space trace rings and sampling ([system §13](../design/system.md)): counter frequency and start in the header, rings reused on thread exit and refusals counted, ids that cannot collide (F-system-109 to -111, carried from M1) | |
| static ACPI tables and PCI enumeration | ACPI namespace and AML (M6, M06-1); board quirks (M6) |
| port kit; virtio-net and virtio-blk; net and block class contracts | `net` service (M5), NVMe (M7) |

## Parts

| Part | Design |
|---|---|
| Kernel hardware objects | [kernel §3.7, §4.4](../design/kernel.md); [drivers §3.12](../design/drivers.md) |
| IOMMU | [kernel §3.7, "DMA confinement"](../design/kernel.md) |
| Discovery, matching, grant | [drivers §3.1 to §3.4, §4.1](../design/drivers.md) |
| Interrupts | [drivers §3.5](../design/drivers.md) |
| Lifecycle and removal | [drivers §2.2, §3.7, §4.2 to §4.6](../design/drivers.md) |
| Classes | [drivers §3.9, §3.10](../design/drivers.md); [storage §4.9](../design/storage.md) |

## Order

1. Kernel: leases, windows, lines, ports, with model checks (`LeaseModel`).
2. Stream semantics and the host backend, then SMMUv3 with tests that provoke
   a translation and a permission fault (kernel §3.7 bring-up order 1, 2).
3. ITS and message vectors; freeze and release to abort.
4. devmgr: firmware tables, PCI, records, matching, grants, state machine.
5. Driver framework over a model device (host tests use the shipping code).
6. virtio-blk, then virtio-net; instance end, restart, unplug, hang.
7. Quiesce list and the panic path.
8. Provider claims against a model provider.

## Interfaces others rely on

- The grant table and `probe/serve/quiesce/removed/health` contract: every
  later driver.
- `Stream` operations and the freeze rule (I3).
- Port kit and the block and net contracts: `net` (M5), NVMe (M7), `fs` (M9).
- Device records and names; platform-record format (board entries in M6).
- Provider claim capabilities and the grant's `provider` entries: M6, M10, M12.
- Block class helper (slots, deadline, reset): M7 NVMe.
- IOMMU `Machine` backend: must also fit VT-d and AMD-Vi.

## Findings to close

| Area | ids |
|---|---|
| kernel | F-kernel-01, -02; F-platform-17 |
| confinement and lifecycle | F-drivers-01, -02, -03, -04, -05, -06, -07, -08, -23, -39, -51 |
| discovery and grants | F-drivers-09, -10, -14, -15; the mechanisms for -11 and -20 (closed on the board, M6). -12, -13, -47 are M10's; -46 is M6's |
| DMA, interrupts, classes | F-drivers-16, -17, -18, -19, -24, -25, -26, -27, -28, -29, -30, -44 |

## Low-level designs

| id | Title | Must settle | Reviewer |
|---|---|---|---|
| M04-2 | Streams, SMMUv3 and take-over | tables, claim without an invalid entry, take-over of a unit firmware left enabled, attach/detach/invalidate order, faults, freeze, a wedged unit, non-coherent tables and ITS, state found at entry and after warm boot, RMRs, order against bus mastering. Takes in M06-2 | Fable: isolation; unrecoverable if wrong |

Notes, no LLD (the design page settles it, or a mistake is cheap to fix):

- **M04-1 Leases and interrupts**: [kernel §3.7, §4.4](../design/kernel.md) gives the operations and the lease states, with `LeaseModel`. Watch: severing across cores, shared lines, vector budget, ITS commands with bounded polls, quiesce list.
- **M04-3 devmgr and the driver framework**: [drivers §3.3 to §4.6](../design/drivers.md). Watch: instance end, device reset and quiet, DMA loans, `provider` entries.
- **M04-4 Provider claims**: [drivers §3.6](../design/drivers.md).

## Hardware sessions

None. H1's table dumps ([M1](M01-boot-kernel.md)) are IORT and MCFG parser test
input; M6 uses them for AML.

## Exit criteria

- arm64: both virtio devices work behind the SMMU; DMA outside an attach and a
  write to a read-only attach fault, are reported and fail that device only.
- amd64: the same drivers work and are listed `unconfined`.
- A test drives frames and block I/O through the port kit.
- A killed driver restarts and its client reattaches; a silent one is ended at
  its deadline; no page is freed before the device is confirmed stopped.
- A driver cannot touch a register, line or requester it was not granted
  (`confined` self-test).
- A panic with traffic running replays the quiesce list and the next boot is
  clean.
- The lifecycle scenarios of [drivers §5](../design/drivers.md) pass on the
  model device.

## Risks and unknowns

- QEMU's SMMU does not show the board's coherence, its firmware-enabled unit
  or its event-queue storm (kernel §3.7 "Unknown").
- QEMU does not show stale caches for a non-coherent ITS.
- Whether the Sky1 RTL8126 path needs a power or reset claim is unverified.
  The claim mechanism is here; a provider the NIC needs is written in M6.

## Questions

None.
