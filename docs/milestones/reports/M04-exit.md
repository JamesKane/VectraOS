# Exit report: M4, drivers and isolation

[M04](../M04-drivers-isolation.md). Shown in QEMU on arm64 (`iommu=smmuv3`) and
amd64 on 2026-12-31. Nothing has run on a board; none was asked for.

| | |
|---|---|
| Host tests | 63 programs (`./vx test`) |
| Boot | `./vx boot`: boot plus four launcher scenarios on each arch |
| Slot scenarios | `./vx boot --slots`, all passed |
| Delivered lines | 44,453 at 53c8fec (`./vx telemetry`) |

## Exit criteria

| Criterion | State | Shown by; what it does not show |
|---|---|---|
| Both virtio devices behind the SMMU; DMA outside an attach and a write to a read-only one fault, are reported, fail that device only | met | `iommu.outside`, `.readonly`, `.recovered` at probe; `port.stray` while serving: the request fails, the device is reset and works. Disk only |
| amd64: the same drivers, listed `unconfined` | met | `port.net` reads devmgr's `trust` |
| Frames and block I/O through the port kit | met | `port.disk`, `port.net` |
| A killed driver restarts and its client reattaches; a silent one is ended at its deadline; no page freed before the device is stopped | met | `port.kill`, `port.hang`, `port.deadline`, `port.restart`; `lib/devrec`, `lib/drvclass` and `tests/m4/driver` |
| A driver cannot touch a register, line or requester it was not granted (`confined`) | met | `driver.confined`: windows cannot be widened or written where read-only, no vector past its own, and no handle it was started with is a lease or makes a window, line or stream |
| A panic with traffic replays the quiesce list, and the next boot is clean | met | "panic with traffic". QEMU's reset stops the devices anyway, so it shows the replay, not the need |
| Lifecycle scenarios of drivers §5 on the model device | met | `tests/m4/driver`: the shipping framework and both drivers over a model virtio device and the fake kernel: no answer, DMA fault, the reset cap, death with work at the device, unplug, stop. The fake stands for the kernel, so it shows the driver's side only |

## Findings

| Findings | State |
|---|---|
| F-kernel-01, -02; F-platform-17 | closed (DMA confinement on arm64 only, decision 28) |
| F-drivers-01, -04, -05, -14, -15, -16, -19, -20, -24, -25, -26, -27, -28, -44, -51 | closed. A hardware watchdog's reset replays no quiesce list (-05) |
| F-drivers-06, -09, -10, -23, -30, -39 | partly: no bus reports removal; `events` is read again, not waited on; names are bus-path ordinals; a driver past its reset cap ends and is restarted, not `failed`; client connections are unbounded; devmgr itself has no host test (its matching, grants and states do, in `lib/devrec`) |
| F-drivers-02, -03, -07, -08, -17, -18, -29 | deferred, recorded in [drivers §3](../../design/drivers.md): power `ctl` and supplies; the ordered shutdown (M5); `waiting(provider)`; a smaller root holder (with AML); a coherence source; more than one MSI-X vector, MSI, wired lines; receive filters |
| F-drivers-11 | the mechanism; the platform record is M6 |

## Not built, beyond the findings

`ctl`'s `unbind`, `bind`, `quiesce` and `power`; the trace recording service and
its files; kernel samples have no frames; a record's `needs`, `own-mmu` and
`dma-bits` below 64 are refused.

## Owed

- Publishing: neither this repository's commits nor the website's are pushed.
- The website was updated in its own repository (branch `feat/cyberpunk-copy`); publishing it is the
  owner's say.
