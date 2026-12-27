# Open decisions

Numbers never change. Each open item has a recommended answer; none is settled
until it is in the Decided table.
`X-nn` refers to [consistency.md](consistency.md).

No numbered question is open. New ones are added here.

## Decided

| # | Date | Question | Decision | Ref |
|---|---|---|---|---|
| 1 | 2026-12-27 | Which machines first? | arm64 (Orange Pi 6 Plus first, the most understood; and QEMU) and amd64 (QEMU), ACPI only. | X-01 |
| 2 | 2026-12-27 | Static linking only? | No. Shared libraries and in-process hot reload, from the first version: "shared libraries and hot reload are what makes it hackable." | X-02, system §11 |
| 3 | 2026-12-27 | No C or C++ programs in v1? | Yes, only because Vulkan is delayed: revisit when Vulkan returns. | X-03 |
| 4 | 2026-12-27 | Defer Venus, GL ES, the Vulkan layer and CTS? | Yes. | X-32 |
| 5 | 2026-12-27 | Defer swarm membership, unlock and replication? | Yes. Concentrate on remote sessions, to minimize boots through a host OS, which were one source of slowness. | X-26 |
| 6 | 2026-12-27 | No on-device installer in v1? | Yes, provided it does not contradict item 5. It does not as long as updating a running machine over a remote session is in v1; only first install and recovery use a host. | X-33 |
| 7 | 2026-12-27 | First program list | As recommended: compositor, input, toolkit, text, terminal, rc, deskbar, tracker, preferences. | X-34 |
| 8 | 2026-12-27 | An asynchronous kernel call? | Yes. | X-05 |
| 9 | 2026-12-27 | A kernel Counter as the one timeline? | Yes. | X-08 |
| 10 | 2026-12-27 | Scheduling model | Fixed priority with budgets; the "intent" principle is dropped. | X-10 |
| 11 | 2026-12-27 | Ship an IOMMU driver in v1? | **Yes, required.** "This was supposed to have been shipped with the 6 Plus. Must have." and "Yes, I meant SMMU." SMMUv3 is part of v1 and of Orange Pi 6 Plus bring-up, and drivers are confined. | X-15, [kernel §3.7](../design/kernel.md) |
| 12 | 2026-12-27 | Keep the panic quiesce list? | Yes. | X-17 |
| 13 | 2026-12-27 | Grants and the lock flag in a small store outside the encrypted volume, writable only by the launcher? | Yes. | X-24 |
| 14 | 2026-12-27 | Which checks block a merge? | "Only broken builds until RC1 stabalization. This was the #1 velocity kill in the original." A merge is blocked only if amd64 or arm64 does not build. Everything else may run and report. Which gates switch on is decided at RC1 stabilisation. | X-35 |
| 15 | 2026-12-27 | Is a board run owed for driver changes before a release? | Yes, owed and recorded before a release. It does not block a merge (14). | drivers §7 |
| 16 | 2026-12-27 | May implementers use the clean-room Valhall and panthor specs? | Yes, under the same clean-room rule as before. Not needed for RC1. | graphics Q1 |
| 17 | 2026-12-27 | Drop hard links, symlinks, and uid/gid/mode/atime? | Yes. | storage Q1 |
| 18 | 2026-12-27 | May user-built modules be loaded into the compositor and other trusted processes? | Yes, only with the `push` right, with a lamp while loaded. | system §11.14 |
| 19 | 2026-12-27 | Except a linking model from Vestra's feature freeze? | Yes: "that's implied, yes." | [vestra-requirements](vestra-requirements.md) |
| 20 | 2026-12-27 | Who owns the file page cache? | `fs` owns cache and eviction; the kernel adds a machine-wide pressure signal; no kill bands. | X-13 |
| 21 | 2026-12-27 | Does a supply need a kernel object? | No: devmgr derives one register lease per (instance, supply set); the kernel adds shared-line delivery and a Trap function mask. | X-16 |
| 22 | 2026-12-27 | Is `keyd` its own service? | Yes: trusted prompt when the compositor is up, console otherwise. | X-25 |
| 23 | 2026-12-27 | VectraOS as the board's default boot entry? | Yes, once the base image holds a session. | [remote-loop](remote-loop.md) |
| 24 | 2026-12-27 | A remote power switch and serial adapter? | **No remote power switch.** "Anything tested on the hardware needs a human in the loop." The serial adapter stays connected. | remote-loop §6, §7 |
| 25 | 2026-12-27 | Node key and trusted terminal keys unencrypted on the ESP? | Yes; anyone with the disk can then impersonate the node. | remote-loop R5 |
| 26 | 2026-12-27 | Commit a pushed update only when the host reconnects and confirms? | Yes; automatic commit stays for a machine with no one pushing. | remote-loop §5 |
| 27 | 2026-12-27 | USB, HD Audio, GPU and VPU without an SMMU in front? | Accepted as named, reported `unconfined`; check USB and audio on the board. | [kernel §3.7](../design/kernel.md) |
| 28 | 2026-12-27 | An amd64 IOMMU driver for RC1? | No; the interface must fit VT-d and AMD-Vi. | kernel §3.7 |
| 29 | 2026-12-27 | What is the first release candidate? | "We'll focus on the 6 Plus until all base components minus GPU, NPU and VPU are complete as the first release candidate." | [scope](scope.md) |
| 30 | 2026-12-27 | When is versioning enforced? | "None of the protocol versioning is enforced until the feature freeze for a release candidate to avoid the churn problem." | [decisions](../design/decisions.md) |
| 31 | 2026-12-27 | Does amd64 stay? | "AMD on QEMU has to remain for keeping [seams] clean, but yes." Built and tested from the start; a build break blocks merges (14); amd64 features are not RC1 release criteria. | [scope](scope.md) |
| 32 | 2026-12-27 | Split the loader so each slot carries its BootInfo builder? | Yes, before the first board deploy. | remote-loop §5 |

The design pages hold smaller questions in their last sections. Their
recommendations stand unless you object.
