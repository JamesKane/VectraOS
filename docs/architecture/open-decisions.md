# Open decisions

Numbers never change. Each open item has a recommended answer; none is settled
until it is in the Decided table.
`X-nn` refers to [consistency.md](consistency.md).

33 to 43 are open, from the [milestone designs](../milestones/README.md). 33
holds up the linking design (M0), so it is the first one needed; 42 is asked
only at RC1 stabilisation.

## Open

### 33. Should Vestra's hot reload rules replace system §11's carry-over and migration?

Two designs disagree. [system §11.11](../design/system.md) carries a reloadable
image's `Atomic` and `RawCell` statics to the new code, allows `@thread_local`
there, and moves state to a changed layout with a developer-written `migrate`.
Vestra's `docs/07-dynamic-linking.md`, a second draft and not yet part of SPEC,
records as agreed by the user on 2026-12-27 that a reloadable image has no
changeable or special statics and no `@thread_local`, that the state's type
belongs to the host, and that there is no migration. The full list of
differences is in [vestra-requirements](vestra-requirements.md).

**Recommendation: yes.** It still meets decision 2 (shared libraries and hot
reload from the first version), removes the riskiest loader code, and makes old
and new code safe to run together with no quiescing for layouts.

**What is lost:** a change to the state's type, or to a method in the package
that declares it, needs the host process restarted. The state survives only if
the program wrote it out and reads it back. A library that holds a changeable
static or a thread-local cannot be hot reloaded at all, only replaced by
restarting the processes that use it. Migration can be added later, but would
need the language to accept it.

Settle runtime symbols with it: the draft hides `memcpy` and the like in each
image; keeping one set in the root (V-19) is recommended.

If yes, system §11, V-05, V-10, V-11, V-13 and [M8](../milestones/M08-live-change.md)
are edited to match. Until then none of them changes.

### 34. What language is the host tool `vx` written in?

`vx` builds, makes disk images, runs QEMU and, from M5, speaks the session
protocol to a node ([platform §8](../design/platform.md) question 3).

**Recommendation:** Swift for build, image and QEMU (Swift is already needed to
build the compiler); the session client in Vestra on the hosted target at M5,
so the wire and handshake code exists once.

### 35. Does RC1 defend against speculative execution?

[kernel §7](../design/kernel.md) question 4 (F-kernel-25) has no answer. It
affects the kernel's entry path (M1).

**Recommendation:** no mitigations beyond firmware defaults (a hobby system,
not hardened), recorded, with the entry path left able to take them later.

### 36. May the first board deploy delete the original's installed system?

VectraOS's ESP, the 249 MiB partition on the board's second NVMe drive, holds
the original's installed system, which leaves no room for two boot slots. It is
the only partition we may write.

**Recommendation: yes**, after copying its files off. No other partition is
touched.

### 37. Where is the board's writable partition configured?

The NVMe driver refuses writes outside an allowed partition, because the drives
are shared with other systems ([drivers §7](../design/drivers.md) Q1).

**Recommendation:** nowhere for the ESP: it is the boot partition the boot
record (BootInfo) names. The volume is added by GUID and type in the node
files, and the driver still checks both.

### 38. Where does the encrypted volume live on the 6 Plus?

Today only VectraOS's ESP is writable, and the tool that formats a volume
(`vx disk`) runs on the development machine.

**Recommendation:** you create one dedicated partition from the host OS, once;
its GUID goes in the node files and the NVMe write gate. Formatting is then
done over a session by the same code pushed to the board, so re-formatting
needs no host-OS boot.

### 39. May the volume be unlocked over a remote session?

A reboot or warm boot forgets the key, so each one needs the passphrase typed
at the board. Decision 22 gives `keyd` two askers: the trusted prompt and the
console.

**Recommendation: yes**, a third: a typed `unlock` operation on an `admin`
session, passed by `gate` to `keyd`. The cost is that the passphrase crosses
the network (inside the encrypted session) and a stolen `admin` key can try
passphrases.

### 40. Are `vt` and the window-manager plug-ins out of RC1?

[scope](scope.md) reads `vt` and the plug-ins (chords, master-stack) as not in
RC1, but [desktop](../design/desktop.md) §3.13 makes `vt` the terminal's
emulator and §3.14 lists two providers for keys and layout.

**Recommendation:** `vt` is built as a library inside the terminal, not a
separate program; default chords and layout are built into the compositor; no
separate provider programs in RC1.

### 41. Does RC1 need an SD host (SDHCI) driver?

[scope](scope.md) lists SD, but the 6 Plus microSD slot is a USB card reader
([drivers §6.2](../design/drivers.md)).

**Recommendation: no.** The slot works through USB storage, which satisfies
"SD". Write SDHCI when a board needs it.

### 42. Which gates switch on at RC1 stabilisation? (asked at M13)

Decision 14 leaves this until then, to be chosen with baseline figures in hand.

**Recommendation:** both architectures build; host unit and QEMU boot tests;
the remote-loop fault list; versioning checks. Budgets, size and lint only
report. A board run is owed per release, never per merge.

### 43. Must builds after RC1 read an RC1 volume and trusted store?

It settles what on-disk formats may do after the freeze.

**Recommendation: yes.** From the freeze, on-disk formats change only behind a
version or feature flag.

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
