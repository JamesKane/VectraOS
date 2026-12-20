# Athanor exit run: waivers, defaults and open questions

This is the note the exit run (scope doc §12.2) points to. It lists what
the exit run does not cover, what it would take to cover it, the choices
made without the owner, and what is still the owner's to answer. Source:
`docs/athanor-rework-scope.md` §12 (progress in §12.5). State as of
2026-12-19, branch `athanor`.

The exit run is `vx ci` with Athanor as the kernel on arm64 and amd64.
`host-test` (`swift test`) is not an exit condition (the owner,
2026-12-19): Kit and the apps lost `@MainActor` for Embedded, so the
apps' host tests no longer build.

## Waived from the exit

Each line says what it would take.

- **Venus and the GPU.** Needs a GPU class, a virtio-gpu 3D driver and the
  Vulkan stack over Athanor's leases and Memory, and Radharc's GPU
  composition path. Radharc draws on the boot framebuffer today.
- **Audio.** Needs the audio class and service and a driver (hda, virtio-snd)
  on Athanor's lease and IRQ model.
- **Net beyond the link.** Needs virtio-net, the ip stack and `/net`, ported
  over FDIO and Node. Only the virtio-console byte link exists.
- **TLS.** Needs the net first, then the TLS 1.3 code over Athanor's Memory.
- **9gate.** Needs the net, and the Noise handshake for its link.
- **Swarm.** Needs the net, Noise and 9gate.
- **SDK and hot reload.** Needs the SDK ported off Croi's `sdk/native` and a
  reload path over Radharc's windows; Kit now has `KitPlatform` instead.
- **rv64.** Needs Athanor's rv64 arch code (boot, MMU, trap, timer, warm
  boot), a CMake preset, and tier 1's rv64 build. It left `vx`'s arches.
  Decision pending: scope §8 and §12 earlier said it blocks the merge.
- **The board (Orange Pi 6 Plus) and any real hardware.** Needs a device-tree
  or ACPI boot on the board, the drivers it uses, and `vx bench` runs there.
- **IOMMU (VT-d, SMMUv3).** Needs per-device DMA translation in the kernel
  and a lease op to bind a device to a domain. QEMU boots here run without.
- **Noise IK.** Needs the handshake and keys in factotum or the link. The
  cpu link runs in the clear, so D77 is superseded for that transport only.
  Update over a clear link lets anyone holding the socket replace the
  system: acceptable for QEMU.
- **`Submit_Ring`.** Object kind 15 is reserved for it in `abi.h` (design
  `00` §4). Needs the kind, its calls and a user of it (a driver's submit
  queue); nothing needs it for the exit.
- **Q9 and Q11 (page loaning), and Croi's deletion.** Named as deferred in
  the plan's phase list. Q11 matters only on 1 to 2 GB machines. Croi stays
  in the tree until the owner says it goes.
- **NUMA.** Needs a topology in the handoff and per-node frame lists. QEMU
  guests here have one node.
- **devmgr.** Needs a lease-narrowing op (an `abi-golden.txt` change,
  conformance checks and a driver-host protocol). Drivers bind by PCI id in
  their own programs with `authority 5` for now.
- **NVMe.** Needs a driver over a narrowed lease, and DMA. Nothing in
  QEMU's fixed device set uses it.
- **xhci and usb-storage.** Needs the two drivers, a USB bus and the block
  class client. `usb-storage` and the USB rows in `docs/hardware` are
  `planned`.
- **sdhci.** Needs the driver and a block class client; board-only.
- **virtio-gpu 2D.** Needs a display driver and a scan-out path for Radharc
  in place of the boot framebuffer.
- **rtc driver.** Needs a driver (CMOS on amd64 needs I/O ports the lease
  has no op for; arm64's PL031 is in the DSDT) and a way to set the clock.
  Nothing sets the clock now.
- **Per-client `grant`.** Needs the `grant SERVICE a,b,c` directive, a
  launcher badge with a reserved high half per client, a `client=` arg to
  Radharc, a hook in `IPCService`, and Radharc views per client. Fable
  advised it is not needed for the exit. Until it lands, Radharc gives every
  client all nine grants, a regression from Croi's least privilege.
- **Croi's `terminal`.** Superseded by `vt` (rc in a window); not ported.
  The pty and kbdfs multiplexer it was has no counterpart.

Also not done inside work that is otherwise done:

- Crash records carry registers but not mappings.
- `vx remote boot` is untried against warm boot; a cpu session does not
  survive a warm boot.
- Radharc and Kit: Radharc's `layout`, `shortcuts` and `chooser` serve
  nothing; the deskbar's GPU gauge has no source; notices' per-client
  attribution; Tracker's chooser and live queries (taisced answers
  `unsupported`); the deskbar does not start Tracker on demand. Several wheel
  notches in one pointer report arrive as one event.
- Leases: no Signal on a lease (STATE is polled), no owner-death sever, no
  frame quarantine after a forced stream end. Last-reference death covers
  Memory and Signal only.
- The launcher has stalls not root-caused beyond the data race that was
  fixed. A wired interrupt line still has one holder (message interrupts,
  per-core steering and DESTROY of one line exist; sharing a pin does not).
- The panic record has no backtrace, and the release image is not smaller.
- Kernel suites still owed: the lean boot.
- Kernel limits: userland runs on core 0 only (interrupts are steered to
  every core, their wakeups go to core 0); a line never moves core; MSI takes
  one vector; arm64's ITS DeviceID is the requester id (no IORT); no priority
  ceiling; objects die with their maker (design 09 Q24); no IOMMU (D12).
- Install: install into an existing ESP (`--taisce keep`), update without a
  slot, the terminal commit, encrypted volumes and unlock, the console
  prompt path, MBR disks. `vx install` (Croi's app installer, D188) is
  waived with the launcher's app install.
- Link: Noise, keys, `onLink`, TCP, concurrent sessions, read-ahead, fs(4)
  emulation, wstat, mapped files (no exec from `/mnt/term`), msize
  negotiation.
- Retired as Croi-specific, with no port: proc, kbdfs, mouse and ramdisk
  (§12.6), `syscall-statuses` and the Channel, Port, PortRing, PortRace,
  Counter, Vmo and Bind suites (§12.2).

## Defaults taken without the owner

For review. None of these blocked the work.

1. The 5e clock: the loader reads UEFI `GetTime` before ExitBootServices
   and puts it in handoff words 42 and 43, and the kernel in support-page
   words 4 and 5 (`Clock.realtime`). It adds two handoff words and two
   support-page words. Setting the clock is deferred.
2. `vx install` (Croi's app installer) is waived.
3. ESP names stay `\croi\...` and `\EFI\vectra`.
4. Update over a clear link is insecure (QEMU only).
5. The ESP is found by its `croi/bootfs.img`, so two installed systems on one
   machine are not told apart.
6. Warm boot's new kernel op (Trap function 3 `WARM_BOOT`, and function 4
   `TRACE`) was taken as proposed unless the owner says otherwise (§12.7).
7. The launcher's tree is the process list; programs rc starts are visible
   only to that rc (§12.6).
8. MINT_EXEC is held by the launcher and rc, never taisced (§12.6).
9. Time and trace leave slice 3; proc, kbdfs, mouse and ramdisk retire (§12.6).
10. The deskbar gauges read empty until their sources exist; the terminal's
    pty and keyboard path are in 6b; one `apps-test` style program checks
    each app (§12.8).
11. Fable's slice designs (§12.6 to §12.10) were followed as written.
12. Radharc's per-client grants wait until after the boot (Fable's advice,
    §12.5).
13. Kit is edited in place (no `@MainActor`, synchronous handlers, `Lock`
    in place of `Mutex`); Croi need not keep building (§12.8).
14. `man` is not ported as a command (a script command in Croi).
15. Only user threads are sampled by the kernel trace; idle and kernel time
    are not (4f).
16. `host-test` is not an exit condition (the owner's call, 2026-12-19, so
    listed in §12.5 for the record).

## Open owner questions

From scope §12.4, and what has come up since.

- Wiring: the owner decided Athanor is the kernel `vx` builds, and the
  `--kernel` switch is dropped. Closed.
- rv64: waived by the deferral, or still a blocker of the merge? Open.
- Man pages: gated from slice 2, or owed until the exit run? Open. Section 2
  (`ath-*`) is gated by `vx man --check` now; sections 1, 4, 6, 7 and 8
  still hold Croi text (`docs/athanor-man-audit.md`).
- Which QEMU-only drivers count for replacement (NVMe, USB, sdhci)? Open;
  the plan waives them.
- Unlock without Noise: factotum-based unlock in or out? Open.
- Warm boot's kernel op and the interrupt mechanism (D77's notes in
  Croi): the op is built; whether to keep it as it is, is open.
- The ESP's names (`\croi\...`): keep or rename to Athanor's, and what
  happens to the croi directory on an existing install?
- Does the exit run stand without the board? The roadmap's V6 items
  (board, GPU, audio) have no Athanor path yet.
- `vx bench` and the timing budgets: Athanor has none of Croi's budgets
  judged on the Sky1. Which carry over, and when?
