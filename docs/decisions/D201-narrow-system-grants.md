# D201. No service holds the whole system resource: each manifest names the ranges it uses, `power`, `iommu` and `msi` join `tracing`, `info`, `profile`, `gpupriority` and `reload`, and a check fails a manifest that says `resource system` (2026-11-29; completes D198)

D198 gave the compositor's GPU priority a range of the system resource of
its own, and noted that three programs still held the system resource's
ranged root, from which a child of any range can be made, that range
included: devmgr, crashd and the peer bench. A program that could make any
range is a program whose compromise is all of them, which is not what a
capability system is for, and the GPU right was only as narrow as its widest
holder.

## The audit

Every manifest that said `resource system`, and what the program made of it:

| Program | What it made of the root | Now |
|---|---|---|
| devmgr | three children: the IOMMU range (`DMA.iommuSystemBase`, 8), the MSI range (`Interrupt.msiSystemBase`, 11) and the power range (`Power.systemBase`, 5), handed on to the hosts and the quiesce list | `iommu`, `msi`, `power` |
| crashd | the root itself, to `Power.clearCrashLog` and `Power.panicOnPurpose`: both are `system_powerctl`, which needs the power range | `power` |
| peer bench | the root, to carve a profile range for the libc's `sched_setaffinity` (a CPU-mask profile, pinning to CPUs 10 and 11) | `profile` |

No manifest says `resource system` now, and none is an exception.

## The decision

1. **One directive per range, as before.** `power`, `iommu` and `msi` join
   `profile` and `gpupriority`: the launcher makes each range from its own
   root (`launcher/Main.swift`) and hands it as an argument of the program's
   system resource (6, 7 and 8; the whole root was 0, tracing 1, info 2,
   reload 3, profile 4, GPU priority 5). Each is refused without the
   launcher's range (`no power resource to grant`) and in an app on the
   volume (`isn't allowed in an app on the volume`).
2. **The libc's affinity uses the profile range as it is.** The first
   `sched_setaffinity` of a process used to carve a profile range from the
   system resource it held; it now looks first for the profile range a
   manifest gave (a duplicate of it, so the program's own use stays), and
   only then for a system resource or the root resource (the self-tests).
3. **devmgr and crashd take the ranges they were given** where they made or
   took the whole: devmgr's three children and crashd's power handle are the
   handles the launcher made, so neither can make any other range, range 18
   included.
4. **A check.** `BoardCheckTests.noShippedManifestHoldsTheWholeSystemRoot`
   walks every `*.manifest` and `*.manifest.in` in the tree and fails one
   that says `resource system`. A program that truly needs the whole root
   would be named in that file's list with the reason; the list is empty.
   (The launcher itself holds the root: userboot gives it to it, and it
   makes every range above. That is the one holder.)

## Left open

- The launcher holds the whole root and makes the ranges for the manifests;
  a launcher compromise reaches every range. It has no path to a program but
  a manifest of bootfs.
