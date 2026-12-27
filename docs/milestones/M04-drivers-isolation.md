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
| static ACPI tables and PCI enumeration | ACPI namespace and AML (M6, M06-1); board quirks (M6) |
| a `provider` kind reserved in the grant | provider claims: power, clock, reset, buses (M10) |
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

## Interfaces others rely on

- The grant table and `probe/serve/quiesce/removed/health` contract: every
  later driver.
- `Stream` operations and the freeze rule (I3).
- Port kit and the block and net contracts: `net` (M5), NVMe (M7), `fs` (M9).
- Device records and names; platform-record format (board entries in M6).
- The grant's `provider` entries: M10 fills them.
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
| M04-1 | Leases and interrupts | subset derivation, severing across cores, shared lines, vector budget, ITS commands with bounded polls, quiesce list | Fable: isolation and concurrency |
| M04-2 | Streams and SMMUv3 | tables, claim without an invalid entry, take-over of an enabled unit, attach/detach/invalidate order, faults, freeze, a wedged unit, non-coherent tables | Fable: isolation; unrecoverable if wrong |
| M04-3 | devmgr and the driver framework | grant, state machine, instance end, device reset and quiet, port kit, DMA loans, reserved provider entries | Fable: isolation; every driver builds on it |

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
  Providers are M10; if the NIC needs one, that part moves into M6.

## Questions

None.
