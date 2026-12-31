# Exit report: M4, drivers and isolation

[M04](../M04-drivers-isolation.md). Shown in QEMU on arm64 (`iommu=smmuv3`) and
amd64 on 2026-12-31. Nothing has run on a board; none was asked for.

| | |
|---|---|
| Host tests | 61 programs (`./vx test`) |
| Boot | `./vx boot`: boot plus four launcher scenarios on each arch |
| Slot scenarios | `./vx boot --slots`, all passed |
| Delivered lines | 44,453 at 53c8fec (`./vx telemetry`) |

## Exit criteria

| Criterion | State | Shown by; what it does not show |
|---|---|---|
| Both virtio devices behind the SMMU; DMA outside an attach and a write to a read-only one fault, are reported, fail that device only | met | `iommu.outside`, `.readonly`, `.recovered`. Only the disk is provoked, at probe; the fault-to-reset path at run time has no boot test |
| amd64: the same drivers, listed `unconfined` | met | `port.net` reads devmgr's `trust` |
| Frames and block I/O through the port kit | met | `port.disk`, `port.net` |
| A killed driver restarts and its client reattaches; a silent one is ended at its deadline; no page freed before the device is stopped | met | `port.kill`, `port.hang`, `port.deadline`, `port.restart`; `lib/devrec` and `lib/drvclass` tests |
| A driver cannot touch a register, line or requester it was not granted (`confined`) | partly | `driver.confined`: the window checks are real; the others pass on a wrong handle type. No requester attempt from a driver: the kernel's lease and stream tests refuse it |
| A panic with traffic replays the quiesce list, and the next boot is clean | met | "panic with traffic". QEMU's reset stops the devices anyway, so it shows the replay, not the need |
| Lifecycle scenarios of drivers §5 on the model device | met, with a limit | restart, unplug, hang, DMA-after-death: `lib/devrec` and `lib/drvclass` tests. The framework, the two drivers and devmgr have no host test; boot scenarios cover them |

## Findings

| Findings | State |
|---|---|
| F-kernel-01, -02; F-platform-17 | closed (DMA confinement on arm64 only, decision 28) |
| F-drivers-01, -04, -05, -14, -15, -16, -19, -20, -24, -25, -26, -27, -28, -44 | closed. A hardware watchdog's reset replays no quiesce list (-05) |
| F-drivers-06, -09, -10, -23, -30, -39, -51 | partly: no bus reports removal; `events` is read again, not waited on; names are bus-path ordinals; a driver past its reset cap ends and is restarted, not `failed`; client connections are unbounded; the framework and drivers have no host test |
| F-drivers-02, -03, -07, -08, -17, -18, -29 | deferred, recorded in [drivers §3](../../design/drivers.md): power `ctl` and supplies; the ordered shutdown (M5); `waiting(provider)`; a smaller root holder (with AML); a coherence source; more than one MSI-X vector, MSI, wired lines; receive filters |
| F-drivers-11 | the mechanism; the platform record is M6 |

## Not built, beyond the findings

`ctl`'s `unbind`, `bind`, `quiesce` and `power`; the trace recording service and
its files; kernel samples have no frames; a record's `needs`, `own-mmu` and
`dma-bits` below 64 are refused.

## Owed

- Publishing: neither this repository's commits nor the website's are pushed.
- The website was updated in its own repository (its latest commit on feat/cyberpunk-copy); publishing it is the
  owner's say.
