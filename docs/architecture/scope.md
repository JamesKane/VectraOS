# RC1: the first release candidate

Decided (29): "We'll focus on the 6 Plus until all base components minus GPU,
NPU and VPU are complete as the first release candidate." Decision numbers are
in [open-decisions.md](open-decisions.md). The list of base components below is
a reading of that and of decision 7; change it freely.

| Area | In RC1 |
|---|---|
| Boot | small fixed loader, a boot stage in each slot, A/B slots, trial and fallback, warm boot, panic record, watchdog |
| Kernel | the whole kernel, with SMMUv3 |
| System | launcher, shared libraries, hot reload, namespaces |
| Remote | [the remote loop](remote-loop.md), update of a running machine |
| Drivers | devmgr, console, GIC, PCIe, NVMe, SD (the microSD slot, through USB storage; no SDHCI driver), RTL8126, USB (xHCI, HID, storage), display engine and DisplayPort, HD Audio, power, clock, reset, thermal, RTC and the small buses the above need |
| Services | volume and encryption (with `keyd`), net, ndb, gate, factotum, time, console, input, plumber, /proc and crash records, power, audio, log |
| Desktop | compositor on CPU rendering, toolkit, text, terminal, rc, deskbar, tracker, preferences |

| Not in RC1 | |
|---|---|
| After RC1 | GPU (Mali core, compiler), NPU, VPU |
| Deferred (3, 4) | C and C++ (only because Vulkan is delayed; revisited with it), Venus, GL ES, Vulkan layer, CTS |
| Deferred (5, 6) | swarm membership, unlock and replication; on-device installer |
| Not in RC1 (40) | separate window-manager plug-ins (chords, master-stack): the defaults are built into the compositor. `vt` is a library in the terminal, not a program |
| Not named, so not in RC1 (a reading) | `drive` |
| Deferred (41) | SDHCI driver |
| Deferred (7) | capture, notices, inspector, about, guide, video, accel, camera, codecs beyond PNG |
| Deferred (1) | devicetree, K1, EHCI, rv64 in CI |

**Machines.** RC1 is judged on the Orange Pi 6 Plus. QEMU is the test tool and
the only one that runs unattended: every test on the board has a person in the
loop (24).
amd64 in QEMU is required from the start (31): built and tested continuously,
a build break blocks merges, so architecture-neutral code and the per-arch boundary
(kernel, boot, IOMMU interface) hold. No amd64 feature or hardware is an RC1
release criterion.

**Merging.** Until RC1 stabilisation only a broken build (amd64 or arm64)
blocks a merge (14). Budgets, tests and checks run on demand and report.
From stabilisation the gates of decision 42 apply: both architectures build,
host unit and QEMU boot tests, the remote-loop fault list and the versioning
checks. Budgets, size and lint only report. A board run is owed per release,
never per merge.

**Freeze.** Nothing is versioned until RC1's feature freeze (30). What is
switched on then is in [decisions](../design/decisions.md). From then, on-disk
formats change only behind a version or feature flag (43).
