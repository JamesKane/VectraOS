# M5: Remote loop (QEMU): high-level design

Process: [README](README.md). Design: [remote-loop](../architecture/remote-loop.md)
(stages Q and A), which this page schedules and does not repeat.

## Goal

A change to the kernel, a driver, a service or a program reaches a running
VectraOS over the network, runs, reports back, and can be made permanent with a
trial that falls back. All of it works in QEMU, arm64 and amd64, unattended.
M6 then has nothing left to invent but hardware.

## Scope

| In | Out (where) |
|---|---|
| `net`: Ethernet, ARP/NDP, IPv4/IPv6, DHCP, ICMP, UDP, TCP, `/net` with grants ([services §3.1](../design/services.md)); `ndb` (`cs`, `dns`, [services §3.2](../design/services.md)) | SNTP (M12); TLS client (not in RC1: [scope](../architecture/scope.md) does not ask for it) |
| `factotum`: what `noise-ik` and the node key need, per-client scope ([services §3.5](../design/services.md)) | keys kept on a volume, consent prompts, lock screen (M9, M10) |
| `gate`: Noise, trust list, built-in session operations, then 9P export and import, read-only ([services §3.3](../design/services.md), [system §6](../design/system.md)) | swarm; rc behind `session <command>` (M11); writing and the rest of 9P (M9) |
| operations `status`, `log`, `push`, `run`, `warmboot`, `update`, `commit`, `rollback`, `reboot`, `panic-record` | `restart` (M8) |
| warm boot; heartbeat-gated watchdog; unconfirmed-boot deadline | real devices (M6) |
| ESP service (reads FAT32, overwrites file data in place), `update`, trial modes | NVMe (M7); FAT32 create, rename and remove (with `fatfs`) |
| `update-loader`: writes `loader.new`, verifies it, swaps and keeps `loader.old`; `update` still refuses a loader (R2; the rest of F-platform-06, carried from M1) | |
| the remote set as one checked list; `vx` host commands | `vx` running on the node |

## Needs

| From | What |
|---|---|
| M1 | loader with slots and record decision module, boot stage, BootInfo, panic record, watchdog arming, log ring |
| M2 | calls, waits, rings, userboot |
| M3 | launcher and supervision (ready, restart, `shutdown` lines), namespaces and grants, Node protocol, bootfs, log, shared-library loader, minimal `/proc` |
| M4 | devmgr with `quiesce` on every driver, SMMUv3, virtio-net, virtio-blk, panic quiesce list |
| M0 | the build refuses an image without the remote set (R3) and checks its dependency closure (R4) |

## Parts

    vx (host) ──Noise/TCP──> gate ──> launcher (run, warmboot, reboot, heartbeat)
                             │  │───> update ──> ESP service ──> block (M4)
                             │  └───> log ring, /proc, panic record
                             ├──────> factotum (transport keys only)
                             └──────> net ──> NIC class (M4)

| Part | Note |
|---|---|
| remote set | the list in [platform §7.1](../design/platform.md): static, in bootfs. Everything on the drawing but ESP service and block is in it; those two are in bootfs, and a session holds without them (R4) |
| node files | key, trust list, network settings from `\vectra\node\` via BootInfo ([platform §3.3](../design/platform.md)); no disk needed (R5) |
| push | into memory, length and SHA-256 checked, then executable only through the one exec holder ([system §11.6](../design/system.md)). `run` needs that here, not at M8 |
| consistent set | build stamp compared before a byte is sent; partial mismatched push refused (R10, R12) |
| warm boot | launcher orders quiesce per R8 and [drivers §4.5](../design/drivers.md); kernel per [kernel §4.5](../design/kernel.md). The running system builds BootInfo and passes a fresh entropy seed and the node files on |
| unconfirmed boot | [platform §4.2, §4.5](../design/platform.md) and R7: supervisor heartbeat only while every remote-set member answers |
| trial | [remote-loop §5](../architecture/remote-loop.md). The loader half is M1's; this adds `stage`/`commit`/`rollback`, `confirmed` and `auto` |
| `vx` | push, reconnect, follow, confirm, collect records, run the §8 faults before a remote-set push (R11); keeps the client of each committed base (R12); counts host-OS boots. all of it in C (46) |

## Order inside the milestone

1. `net` in host tests against an in-memory link; then on virtio-net: address, TCP.
2. `factotum`, `gate` handshake and trust; `vx status`, `vx log`.
   `ndb` follows on the same stack; its database is the image's copy until
   there is a volume (M9). It is not in the remote set.
3. `push`, `run`. The loop is now usable in QEMU for programs.
4. Warm boot, then heartbeat and deadline. Kernel changes now go over the loop.
5. ESP service, `update`, trial, commit, fallback.
6. The fault list, on both arches.
7. 9P export and import. Not on the loop's path, so it is last and may move.

## Interfaces others rely on

| Interface | Used by |
|---|---|
| session operation protocol and roles | M6, M7, M8 (`restart` is added to it) |
| push staging and the exec holder | M8 |
| warm boot order and refusal (R8) | M6, M7 |
| ESP service: files under a GUID-named partition, `\vectra\store\` to the launcher only | M7; M9 (trusted store users) |
| `/net` and its grant words | M9 on; any networked program |
| `vx` batch runner and per-commit result record | M6 board sessions |

## Findings to close

- F-platform-01, -02, -03, -16 (retrieval; the board half is M6), -30, -31, -32.
- F-services-01, -02, -03, -06, -07, -08, -11, -13, -14, -15,
  -19 to -29, -34 (follow with sequence numbers), -45 (for these services).
- Moved: F-services-05, -09 and -10 to M11, with `session <command>`
  ([M05-1](lld/M05-1-session-trust.md) §1.1 S5, §8). F-services-03 is closed
  for the step protocol; its SCRAM half (verifiers at rest) comes with
  `scram-sha-256`, which M5 does not build (S3).
- Proved here, closed where the code lives: F-platform-04, -05, -06 (M1);
  F-drivers-01, -03, -04, -05 and F-kernel-02 (M4).

## Low-level designs

| id | Title | Must settle | Reviewer |
|---|---|---|---|
| M05-1 | Session, trust and factotum | wire records and bounds; handshake and request deadlines and limits; roles per operation; what `gate` holds versus `factotum`; rekey; node key creation; cancel and lost peers; command-session namespace | Fable: cryptography and trust |
| M05-3 | ESP writes, update and trial | FAT32 write order and what a cut leaves at each step; record and manifest writes; service ownership; refusals (`trialRunning`, no room, `loader`) | Fable: crash consistency |

`vx` needs none: host code, cheap to change.

Notes, no LLD (the design page settles it, or a mistake is cheap to fix):

- **M05-2 Push, run and executable authority**: [system §11.6, §11.7](../design/system.md) and remote-loop R10, R12. Watch: staging ownership from bytes to exec Memory with no writable alias, what a pushed program is granted, stamp and set check, memory limits.
- **M05-4 Warm boot and the unconfirmed boot**: [kernel §4.5](../design/kernel.md), [platform §4.4, §4.5](../design/platform.md), remote-loop R7, R8; a mistake costs a power cycle to the base image. Watch: stop order, restart after a refusal, heartbeat path, deadline owner, amd64 without a watchdog.
  Also the SMMU half: adopt and kept memory
  ([M04-2](lld/M04-2-streams-smmu.md) §4.1, §4.8), moved here from M4.
- **M05-5 `net`**: [services §3.1](../design/services.md) gives the tree, grants and internal structure; one service, restartable. Watch: isolation between clients, the ring data path, table limits, link loss.

## Hardware sessions

None. One short errand is worth doing during M5 so M6 starts with fixtures: at
the board, in the host OS, the person dumps the ACPI tables and the PCI
configuration listing and copies them over (read-only, one host boot, recorded).

## Exit: show

- `vx` changes, in one QEMU run with no restart of QEMU: a program (`run`), a
  driver or service (`warmboot`), the kernel (`warmboot`).
- An `update` that commits on reconnect; one that does not, and falls back.
- Every fault in [remote-loop §8](../architecture/remote-loop.md) with its
  expected outcome, on arm64 behind the SMMU and on amd64; a locked volume is
  shown at M9, where there first is one (owner, 2027-01-01).
- A bootfs without `gate` refused at build; forced in, it falls back.
- Warm boot to session time and push MB/s, reported, not judged.

### Shown by

Names are those `vx boot` prints, on arm64 (`iommu=smmuv3`) and amd64; "slots:"
are those of `vx boot --slots`.

| Exit | Scenario |
|---|---|
| program, service, kernel in one QEMU run | launcher: remote loop |
| an update that commits; one that falls back | launcher: update, committed; update, falls back (rebooted); fault: a boot image without gate (deadline) |
| a bootfs without `gate` refused; forced, it falls back | `lib/remoteset` host test; fault: a boot image without gate, forced in |
| warm boot time and push MB/s | printed by launcher: remote loop |
| trial `auto` and `manual`, `rollback`, `reboot other`, batch and record, `update` by the base's client | launcher: trial modes and rollback |
| `panic-record` over a session | fault: kernel panics after the supervisor starts |
| a commit tells the kernel, which a warm boot ignores: its panic resets, confirmed or not | host: test_abi, test_heartbeat; launcher: warm boot, confirmed, panic; warm boot, panic |
| status says there is no watchdog | launcher: warm boot (`watchdog=none`) |
| `gate` stops answering when `factotum` or `net` hangs (M05-1 §4.2) | launcher: gate, factotum hung; gate, net hung |
| without an entropy source `factotum` is never ready (M05-1 §7) | launcher: no seed |
| `import`: read, a dropped peer, redial, `unimport` (item 7) | launcher: import |
| the IOMMU unit adopted across a warm boot (arm64, ranges given by `test.rmr`) | launcher: warm boot, reserved streams; remote loop, reserved streams |

| Fault (remote-loop §8) | Scenario | Outcome |
|---|---|---|
| push with a wrong hash | launcher: remote loop | refused; the session stays up |
| a boot stage that hangs; one that returns | slots: boot stage hangs; boot stage returns, boot stage panics | the other slot |
| a kernel that does not boot | slots: no kernel | the other slot |
| a kernel that panics before the supervisor | slots: kernel that dies | reset, the other slot |
| and after it | fault: kernel panics after the supervisor starts | reset, the committed slot |
| a bootfs without `gate` | fault: a boot image without gate, forced in | `vx` refuses; forced, the deadline resets to the committed slot |
| a NIC driver that hangs | fault: NIC driver hangs | ended and started again; the session is had again |
| one that refuses quiesce | fault: NIC driver refuses quiesce | ended, the card reset, the warm boot goes on |
| and its card cannot be stopped (amd64) | fault: NIC driver refuses quiesce, card not resettable | the kernel refuses the warm boot; reset to the committed slot |
| a dropped link during a push, during a commit | fault: link dropped during push and commit | nothing installed, the next push works; a lost commit leaves the trial, a lost reply leaves it committed |
| a power cut at each step of update | fault: power cut at each step of update (QEMU reset); `tests/m5/esp` host model | steps 1-5: the running slot; 6: the trial |
| `commit` after a warm boot | launcher: trial modes and rollback | the warm boot is confirmed, no slot committed |
| an expired deadline | launcher: warm boot, deadline; fault: a boot image without gate | reset to the committed slot |
| another BootInfo stamp | launcher: warm boot | refused before anything is stopped |
| a locked volume | M9's exit (owner, 2027-01-01). Here, fault: no disk service shows a session with no ESP service and no volume | |

What QEMU does not show: a reset does not lose writes that were not flushed
(the host model does that); arm64's unit takes a refusing driver's mapping away,
so the refused warm boot happens only on amd64; no watchdog reset.

### Exit record (2027-01-01, QEMU only)

Everything above is shown by the scenarios listed, on both architectures, debug
build. The board was not used. The last run of the whole set was on commit
5e9a4c8: `vx check`; `vx test`, 90 programs; `vx boot --exit`, 54 scenario runs
and the two first boots; `vx boot --slots --exit`, 38 runs. All passed.

Measured, reported and not judged. The host was also building and running other
boots for some runs, and QEMU's user network is not a real link.

| | |
|---|---|
| warm boot, request to new system ready | 4.9 to 6.6 s in that run, eight scenarios at once (the platform §5 budget is 5 s, on the board) |
| push of a kernel and boot image, about 16 MB | 11 to 22 MB/s |

How `vx` does its part (`tools/vx`), added after the record above:

- **R11.** The remote set changed when the kernel, or a member of the set in the
  boot image, differs in content from every set whose faults have passed on this
  host and from the node's committed base's. Then `warmboot`, `update` and a
  `push` of those files first run the §8 scenarios of this tree in QEMU, for the
  node's arch, on a debug build. Files this tree does not build are refused.
  `--no-faults` skips. The boot stage and `cmdline` are not of the set.
- **R12.** `$VX_HOME/base/<node>/` holds the client and set of the committed
  base. Where this client cannot talk to the node, that one is used: for the
  operations without files, and by `update`, which stages and reboots with it
  and commits with this one. `warmboot` is not done across a change of the wire.
  The test stands in for a changed wire by spoiling one handshake; no older
  client exists yet to test against.
- **Record.** `vx batch NODE FILE`, `vx host-boot NODE REASON` and `vx record`
  write and count `hardware/runs.tsv`, by commit. `vx board test` (M6) adds the
  serial capture, asking the person, and what a board session holds.

Moved out of M5:

- To M9 (owner, 2027-01-01): writing through `export` and `import`, per-export
  key lists, `ctl export`, the `.vx` extensions, saved imports, import by host
  name and a place in other namespaces; and of `net`, `/net/log`, `ether0`, TCP
  SACK, IPv6 fragments and route metrics.
- `/data/lib/ndb/local` waits for the volume (M9).
- A multicast filter in virtio-net, which IPv6 needs on hardware (M6).

Differences from the design, to settle or to fold into its pages:

- `update` is refused while the running slot is unproved, including after a
  rollback; it would otherwise overwrite the only good slot.
- `status` has `build=`, which `commit stamp=` names, and `abi=`, which a push
  is checked against.
- The SMMU's adoption and kept memory are built, with the reserved streams they
  are for ([M04-2](lld/M04-2-streams-smmu.md) §1). No firmware seen gives a
  reserved range: the host model covers it, and a debug kernel on QEMU arm64 is
  given one by `test.rmr` (launcher: warm boot, reserved streams; remote loop,
  reserved streams). Still M6's: firmware's own RMR nodes, a unit that is not
  coherent, a display scanning across a warm boot, and take-over. A deferred
  unit is M10's.
- Of drivers §4.5's order: the sweep takes bus mastering off every function but
  bridges and displays (a display keeps what may be scanned out, as at boot).
  One still with a transaction pending after 500 ms is reported, and refuses
  nothing. There is no provider step, no provider existing yet, and resetting
  platform devices and cutting power are the board's (M6).
- On a unit with no IOMMU a driver's report that it reset its device releases
  the device's DMA at shutdown.
- A warm boot is refused where a redistributor cannot turn LPIs off.
- `net` reads a card's link state once, when it opens the port: no driver
  reports a change yet, so routing ignores it (a card whose driver has gone
  still ranks last). A report of link changes is M6's, with the board's two
  ports.
- `poweroff` stops everything but does not turn the machine off.
- No command builds a real node's first image: its key, trust list and network
  settings are made for test images only. M6 needs it.
- A service cannot ask for a smaller budget than 32 MiB.

Not shown by any test: the warm boot's cache, GIC and SMMU handling on
hardware; a watchdog reset; a power cut that loses unflushed writes, outside the
host model.

## Risks and unknowns

- `net` is the largest new code here and the loop waits on it. Start it first; it
  needs only host tests until M4's virtio-net is ready.
- The ESP service writes file data that the loader reads through firmware FAT: check
  the images with a second implementation (`vx fsck`, host tools).
- QEMU proves neither the watchdog's board method nor devices that will not stop.
- amd64 has no watchdog or IOMMU driver: the hang tests there end by deadline.

## Questions

None. Decided (46): `vx` is written in C23.
