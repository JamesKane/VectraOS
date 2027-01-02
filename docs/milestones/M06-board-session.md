# M6: Board session (Orange Pi 6 Plus): high-level design

Process: [README](README.md). Design: [remote-loop §3 stage B](../architecture/remote-loop.md),
[drivers §4, §6](../design/drivers.md), [kernel §3.7](../design/kernel.md).
Board record (read-only):
`/Users/jkane/Projects/OS/VectraOS/docs/boards/orangepi-6-plus/README.md`.

## Goal

The board holds a session over its own NIC, behind the SMMU, warm-boots into a
rebuilt image and back, and starts VectraOS by default. From then on an ordinary
change costs no host-OS boot.

## Scope

| In | Out (where) |
|---|---|
| kernel on Sky1: PL011 from DBG2, 12 mixed cores, GIC-700 and ITS, SBSA watchdog | cpufreq, thermal, idle states (M12) |
| ACPI tables and namespace, PCIe enumeration (MCFG) in devmgr | power, clock and reset providers, unless the NIC path needs one (written here, on M4's claim mechanism) |
| SMMUv3 on the PCIe unit (`0x0B010000`), taken over from firmware if on; reserved streams (RMR), moved here from M4 ([M04-2](lld/M04-2-streams-smmu.md) §1) | display unit (M10), NPU (after RC1) |
| RTL8126 driver with its microcode | NVMe (M7), USB (M10) |
| the M5 remote set and warm boot on real devices; base image; default boot entry | writing any disk from VectraOS (M7) |

## Needs

- M5 complete. M4: devmgr, leases, stream and SMMUv3 backend, message
  interrupts **through a GIC ITS** (arm64 virtio needs it, so M4 has it), PCI
  enumeration, quiesce. M1: loader, boot stage, DBG2 console, watchdog from
  GTDT, panic record.
- `vx disk` writing a bootable image with only an ESP, for a USB stick.
- At the board: the serial adapter (3.3 V, UART2, 115200), a cabled port, the
  host OS for one deploy.

## Parts

| Part | What is new over QEMU | Source |
|---|---|---|
| kernel platform | boot core MPIDR `0xa00`; erratum 2941627; ITS not cache-coherent (clean tables and commands); watchdog refresh by rewriting WOR; PMCR written whole; Device-memory and unpowered-register hazards | board record; [platform §6](../design/platform.md), [drivers §6.1](../design/drivers.md) |
| platform facts | what firmware gets wrong or omits, each with a source. M6's one is the kernel's: the unit it may take over. devmgr's platform record file arrives with its first user (M7) | [M06-1](lld/M06-1-acpi-aml.md) §3.4 |
| ACPI | the DSDT names objects that do not exist; `_STA` can lie; never read a bus MCFG does not decode | [drivers §4.1](../design/drivers.md) |
| SMMUv3 | unit found enabled or off (both seen): abort, disable, rebuild, enable; RMRs; `dsb` before the command producer index; possible event-queue storm | [kernel §3.7](../design/kernel.md) |
| RTL8126 | net class driver: two ports, `rge0` cabled; keep a link found up; advertise 1 G by default; RXDV gate around reset; rev 2 microcode (BSD-2-Clause, compiled in) | [drivers §6.2](../design/drivers.md), [platform §3.7](../design/platform.md) |
| base image | the remote set built for the board, under 96 MiB, `status` showing confinement and coherence sources | [platform §7.1](../design/platform.md) |
| `vx board test` | the batch runner: serial capture throughout, per-commit record, says when it needs the person | [remote-loop §3.1](../architecture/remote-loop.md) |

Only the BSD driver and public specifications may be read for the NIC and the
board. No GPL source.

## Order inside the milestone

1. Before the board: ACPI and platform record against the dumped tables in host
   tests; RTL8126 against a model of its registers; takeover of an enabled SMMU
   as a QEMU or host test.
2. Session A (console). 3. Session B (devices to a session).
4. Session C (base image, default entry, warm boot, faults).

A session is prepared until the step before it has passed; nothing untested in
QEMU or host tests goes to the board that could have been.

## Hardware sessions

The steps and batches: [board-sessions.md](board-sessions.md).

Until a session is held, the image comes from a **USB stick**: the person writes
it on the dev machine (`vx disk`), moves it to the board and picks it in the
firmware menu. A new try costs a stick swap, not a host-OS boot.

| Session | Person does | Proves |
|---|---|---|
| A: first light | connects serial and cable; boots the stick; power-cycles after hangs | loader, boot stage, console, all cores, timer, ITS self-interrupt, ACPI load, PCI listing matching the dump |
| B: to a session | stick swaps as needed; reads the port LED | SMMU takeover, a provoked DMA fault reported, MSI, link, DHCP, `vx status` and `log` |
| C: base and loop | one host-OS boot: copies the original's installed system off VectraOS's ESP and deletes it, touching no other partition (36); writes the base there, puts its entry first in BootOrder. Then only watches; at the end unplugs the cable and power-cycles when asked | cold boot from NVMe by firmware, repeated warm boots, `run`, a rebuilt kernel and back, then watchdog reset, panic on the serial capture, unconfirmed warm boot expiring |

Order in C: warm boots first, then what may need a hand. End C with the two
panic-survival experiments of [remote-loop §6](../architecture/remote-loop.md)
(`SYSTEM_RESET2`; warm-booting a held base on panic), since each is one reset.

After C, returning to the host OS is by the firmware menu; `reboot other` needs
the record written, which is M7's.

## Interfaces others rely on

| Interface | Used by |
|---|---|
| the kernel's platform table and its key (OEM id, OEM table id) | M7, M10, M12 |
| PCI function start and stop behind the SMMU, warm-boot handover of the unit | M7 (NVMe), M8 (driver restart) |
| ACPI device records and links in devmgr | M10, M12 |
| `vx board test` and `hardware/runs.tsv` | every later board session; the RC1 owed runs (decision 15) |
| the deployed base image and default entry | M7 onward |

## Findings to close

F-platform-12 (one ACPI module, on real tables), -16 (board half: serial is the
authoritative channel; experiment results recorded), -28;
F-drivers-11, -17, -20, -46; F-drivers-08 (the interpreter's share).

## Low-level designs

| id | Title | Must settle | Reviewer |
|---|---|---|---|
| [M06-1](lld/M06-1-acpi-aml.md) | ACPI and AML | interpreter subset and limits; where it runs and with what authority; what devmgr does with the answer; tolerated faults | Fable: firmware bytecode with hardware access is a memory-safety and isolation boundary |

Notes, no LLD (the design page settles it, or a mistake is cheap to fix):

- **M06-2 Sky1 PCIe, SMMU takeover and ITS**: merged into M04-2.
- **M06-3 RTL8126 driver**: one device, one owner, restartable. Watch: ring and buffer ownership, reset and quiesce, link keeping, microcode condition, what a register model can test.

## Exit: show

- A session to the board; `status` shows the NIC `confined by` the PCIe unit.
- A warm boot into a rebuilt image and back, both reconnecting, with no host OS.
- A power cycle returns to the base image with nobody choosing anything.
- A watchdog reset; a panic captured on serial; a provoked DMA fault reported.
- Host-OS boots recorded, each with its reason; warm boot to session reported
  against the 5 s budget ([platform §5](../design/platform.md)).

## Risks and unknowns

| Unknown | If it goes badly |
|---|---|
| NIC reachable without AML; whether it needs MSI | M06-1 moves ahead of session B |
| firmware honours `LoadImage` from a buffer and the UEFI watchdog | found in A; loader change before C |
| SMMU on or off at entry; event-queue storm | both paths built; rate limit |
| RTL8126 PHY behaviour, known only from the board record and BSD | extra stick swaps in B |
| PSCI reset hangs about 1 in 35 | power cycle; warm boot avoids reset |
| no OS thermal response until M12; the little cores have no known sensor; fan unchecked | keep cores idle in WFI, no soak tests, person present |
| the one deploy is wrong (default entry, no session) | firmware menu back to the host OS; the stick still boots |

## Questions

None. Decided (36): the first board deploy (session C) copies the original's
installed system off VectraOS's ESP and then deletes it. No other partition is
touched.

## Exit record (2027-01-01, Orange Pi 6 Plus)

Every line of "Exit: show" was seen on the board. Results by commit are in
`hardware/runs.tsv`; the console captures are in `hardware/serial/`, which is
not committed and is on the dev machine only. All boot files were built at
2714f33's code; later commits on that day change `vx`, records and docs.

| Exit | Shown by |
|---|---|
| a session to the board; the NIC `confined by` the PCIe unit | session B: `status` says `confined-by=iommu0`; again in C from NVMe |
| a warm boot into a rebuilt image and back, no host OS | session C: into the release build and back to the debug one, reconnecting each time |
| a power cycle returns to the base image with nobody choosing | session C, its last steps, with the cable out over the power cycle |
| a watchdog reset | session C: `mute.cmdline`; no heartbeat, the board reset and came back |
| a panic captured on serial | session C: `panic.cmdline` |
| a provoked DMA fault reported | session B: the NIC's read sent 256 GiB astray, `rge: DMA refused`, the node still answering |
| host-OS boots recorded, each with its reason | one: the deploy of the base image. `runs.tsv` has its line twice, once for each run of session C |
| warm boot to session against the 5 s budget | 4.48 to 4.59 s, request to new system ready, over eight warm boots in two runs of session C; push of a 12 MB set 29 to 34 MB/s |

| Session | Commit | Steps |
|---|---|---|
| A: first light, SD card | 4a8338b | 7 of 7 |
| B: to a session | 2714f33 | 9 of 9 |
| C: base and loop, NVMe | d292a33 | 28 of 28 |
| reset experiment | 05ab78d | 5 of 6: no panic record ([remote loop §6](../architecture/remote-loop.md)) |

Under QEMU at the exit, on the code of 18ce099 with `vx telemetry`'s new
counting rules: `vx check`; `vx test`, 97 programs; `vx boot --exit`, 60
scenario runs passed; `vx boot --slots --exit`, 38. None failed.

What the board booted to: 12 cores, 30485 MiB free, both SMMUv3 units up,
`acpid` with 267 devices from 3 AML tables, 8 PCI functions on 4 segments, both
RTL8126 confined and the cabled one linked at 1000 Mb/s, an address by DHCP.

What the board showed that QEMU and the host tests had not:

| Found | Done |
|---|---|
| 2 GiB of RAM is listed at 512 GiB, past the direct map; its frame records wrapped onto device registers and the board reset | left out of the map by the boot stage (bb9db7c). The memory is not used |
| the `esp` service, with no disk driver, said it was looking for as long as it was up | says it once |
| a batch's QEMU fault runs left stdin non-blocking, and the next question to the person was answered "no" | `vx` restores it before asking |
| `SYSTEM_RESET2` panics OP-TEE; no reset kept a panic record | recorded; the serial capture stays the record |

A run of session C before the one counted passed 20 steps and stopped at the
question `vx` answered for the person; it is in `runs.tsv`.

Not shown:

- The take-over of an SMMU that firmware left on: the PCIe unit was off at every
  cold boot. The display unit, with firmware's reserved stream, was brought up
  from off and adopted across warm boots; whether a screen kept scanning was not
  watched.
- A unit that is not coherent, and IPv6 beyond a link-local address.
- The PCI listing was not compared line by line with the host OS's dump.
- The fan and temperatures were not noted.

Not built, and where it goes:

- `status` names no coherence source and there is no override: the board has
  needed neither ([drivers §3.7](../design/drivers.md), F-drivers-17).
- devmgr's platform record file: M7, with its first user (F-drivers-11).
- ACPI `_DSD` properties are gathered and no driver reads one yet
  (F-drivers-46).
- Resetting platform devices and cutting power at shutdown, moved from M5: no
  device M6 drives needs it.
- The warm-boot-a-held-base experiment of remote loop §6.
- Reach checks for what firmware might place at or above 256 GiB, found in
  review of bb9db7c. This board places nothing of these there. ACPI tables there
  would be hidden from devmgr (new with that change); the IORT and device
  registers there would be used through the direct map without a check; and an
  SMMU described as lying in the left-out memory would be accepted.
