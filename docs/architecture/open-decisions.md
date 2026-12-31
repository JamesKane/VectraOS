# Open decisions

Numbers never change. Each open item has a recommended answer; none is settled
until it is in the Decided table.
`X-nn` refers to [consistency.md](consistency.md).

33 to 43, from the [milestone designs](../milestones/README.md), were decided
as recommended ("Yes, as recommended"); 42 is applied at M13. 44 and 45, from
the library reload design, are decided too, and are
superseded by 47.

## Open

No numbered question is open.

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
| 18 | 2026-12-27 | May user-built modules be loaded into the compositor and other trusted processes? | Yes, only with the `push` right, with a lamp while loaded. | system §11.12 |
| 19 | 2026-12-27 | Except a linking model from Vestra's feature freeze? | Yes: "that's implied, yes." | vestra-requirements (removed, see git history) |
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
| 33 | 2026-12-27 | Should Vestra's hot reload rules replace system §11's carry-over and migration? | Yes. No changeable or special statics or `@thread_local` in reloadable images, the state's type belongs to the host, no migration; one set of runtime symbols stays in the root. **Overridden in part by decision 2, see the note below.** | system §11, vestra-requirements (removed, see git history) |
| 34 | 2026-12-27 | What language is the host tool `vx` written in? | Swift for build, image and QEMU; the session client in Vestra on the hosted target at M5. | platform §7.1 |
| 35 | 2026-12-27 | Does RC1 defend against speculative execution? | No mitigations beyond firmware defaults (a hobby system, not hardened), recorded, with the entry path left able to take them later. | kernel §3.1 |
| 36 | 2026-12-27 | May the first board deploy delete the original's installed system? | Yes, after copying its files off. No other partition is touched. | [remote-loop](remote-loop.md), M6 |
| 37 | 2026-12-27 | Where is the board's writable partition configured? | Nowhere for the ESP: it is the boot partition BootInfo names. The volume is added by GUID and type in the node files, and the driver still checks both. | drivers §3.10 |
| 38 | 2026-12-27 | Where does the encrypted volume live on the 6 Plus? | The owner creates one dedicated partition from the host OS, once; its GUID goes in the node files and the NVMe write gate. Formatting is done over a session by the same code pushed to the board, so re-formatting needs no host-OS boot. | storage §4.6, M9 |
| 39 | 2026-12-27 | May the volume be unlocked over a remote session? | Yes: a typed `unlock` operation on an `admin` session, passed by `gate` to `keyd`. The passphrase crosses the network inside the encrypted session, and a stolen `admin` key can try passphrases. | services §3.3, storage §4.6 |
| 40 | 2026-12-27 | Are `vt` and the window-manager plug-ins out of RC1? | `vt` is a library inside the terminal, not a separate program; default chords and layout are built into the compositor; no separate provider programs in RC1. | desktop §3.13, §3.14, [scope](scope.md) |
| 41 | 2026-12-27 | Does RC1 need an SD host (SDHCI) driver? | No. The slot works through USB storage, which satisfies "SD". SDHCI is written when a board needs it. | [scope](scope.md), drivers §6.2 |
| 42 | 2026-12-27 | Which gates switch on at RC1 stabilisation? | Both architectures build; host unit and QEMU boot tests; the remote-loop fault list; versioning checks. Budgets, size and lint only report. A board run is owed per release, never per merge. Decided now, applied at M13. | [M13](../milestones/M13-rc1-stabilisation.md) |
| 43 | 2026-12-27 | Must builds after RC1 read an RC1 volume and trusted store? | Yes. From the freeze, on-disk formats change only behind a version or feature flag. | [decisions](../design/decisions.md), storage §3.1 |
| 44 | 2026-12-27 | May a library with unchecked code be replaced in running programs? | Yes: "The user knows what they are doing, if they are reloading a library." Reloading is the author's vouching that SPEC §13.5 asks for: no assertion key, no epoch. `vx reload` reports which libraries with unchecked code it replaced. | superseded by 47 |
| 45 | 2026-12-27 | Should added `public` items, and edits to generic or inlined bodies, reload live? | Restart for now. Vestra's comparison refuses them. `vx` counts refusals by reason, and the owner takes it back to the compiler team once it is clear how often it gets in the way. | superseded by 47 |
| 46 | 2026-12-27 | What language is VectraOS written in? | **C23**, the whole system and `vx`: "standard modern C23 instead. No indictments on the Swift or Vestra languages. Simply C is well known and has a larger potential developer base to attract." | [platform §7.3](../design/platform.md) |
| 47 | 2026-12-27 | Keep in-process hot reload? | No: "We can descope the hot-reload in the OS and make it work more traditionally." Shared libraries and plugins stay; new code takes effect when a program or service restarts. Supersedes the reload half of 2, and 33, 44 and 45. | [system §11](../design/system.md) |
| 48 | 2026-12-27 | What licence? | BSD-2-Clause. | [LICENSE](../../LICENSE) |
| 49 | 2026-12-27 | Which hosts build VectraOS? | macOS and Linux, from M0. | [M00-1](../milestones/lld/M00-1-targets-and-output.md) |
| 50 | 2026-12-27 | How is the compiler pinned? | By major version: LLVM 23. `vx` refuses another and stamps the exact version. | M00-1 §3.1 |
| 51 | 2026-12-27 | C style? | snake_case with module prefixes, kernel-like, enforced by clang-format. | M00-1 §3.9 |
| 52 | 2026-12-27 | Do leases and scheduling contexts die with their maker or their last handle? | Last handle: one lifetime rule. | [kernel §2.3](../design/kernel.md) |
| 53 | 2026-12-27 | Is priority donated? | Through calls and through lock waits that name the owner; each domain has a ceiling. | kernel §3.4, §3.6 |
| 54 | 2026-12-27 | Which sleeps besides Wait_Set and Counter? | Address wait keyed across domains, and signal wait. | kernel §3.6 |
| 55 | 2026-12-27 | Breakpoints or an interposed fault endpoint in RC1? | Neither. | kernel §3.3 |
| 56 | 2026-12-31 | Where is the slot record kept, and what happens when a boot stage fails? | A raw partition of its own, and the stage returns to the loader so that the other slot is tried. | [options](../design/boot-layout-options.md), platform §3.2, §4.2 |

**Note on 33 (2026-12-27), history: see 46 and 47.** The question did not say that, under Vestra's
rules, a library loaded with a program (toolkit, text, theme, ipc, std) would
no longer reload and would change only when the program restarts. "It still
meets decision 2" was wrong. The owner did not intend that, and decision 2's
requirement overrides 33 where they conflict: editing a shared library takes
effect in running programs. What stands of 33: one home for each package, one
interface hash with an exact match, every check before anything runs, no
unload, no load-time code, no migration, and the three rules for an image a
program opens itself. What is added: libraries are replaced by generation
([system §11.11](../design/system.md)). Vestra has since specified this (SPEC
§13.5, vestra-requirements (removed, see git history)), with one set of runtime
symbols given up for one in each image. What stays impossible: a layout change
under a running program, and an interface change without rebuilding and
restarting the users.

The design pages hold smaller questions in their last sections. Their
recommendations stand unless you object.
