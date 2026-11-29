# D191. Crash records: crashd holds a crashed process on the launcher job's exception channel and writes a record to /data/crash; the kernel's panic record lives in a RAM region the loader reserves, checked by a CRC, and crashd publishes it at the next boot (2026-11-29, V6g item 12; for the owner to confirm)

V11's debugger waits on two things this decision gives it: a crashed
process kept for a post-mortem, and a kernel panic that is still there
after the machine resets. Today a process that faults and has no handler
is killed at once, its registers gone, and a kernel panic is the console's
text and nothing else: on the Orange Pi 6 Plus with
`croi.halt_on_panic=false` the board resets and comes back as FreeBSD, and
the serial log of the panic is whatever a person had open.

## The donors

The roadmap names todhchai M7's `debugd` (post-mortem attach to a held
crashed process) and NeoVectra's `/tmp/crash/N`. Neither repository is on
this machine (`../todhchai` and `../NeoVectra` don't exist; nothing under
`/Users/jkane/Projects/OS` carries either name), so this design is from the
roadmap's one-line description of them, from `debugging.md`'s post-mortem
paragraph (Todhchai requirement 19: "post-mortem freeze is user space's, as
on Fuchsia's crash service"), and from Fuchsia's crashlog (BSD) for the
panic record's shape. No file is lifted and `IMPORTS.tsv` has no row. When
the donors turn up, `docs/provenance.md` makes them the spec for what
`debugd` adds beyond this (a typed attach protocol), not for what is here.

## The decision

### A user crash

- **One service holds, records and releases: `crashd`.** It takes the
  exception channel of the launcher's job (`jobs`, as proc(4) does): the
  kernel offers a thread's exception to its thread's, its process's, then
  each job's channel up the tree, so what reaches the launcher's job is
  what nothing nearer handled. This is the kernel's mechanism since K7d;
  nothing in the kernel changes for it. A second mechanism (a new syscall,
  a kernel-side hold) would be a second way to stop a thread in an
  exception. The thread waits in the exception until the handle closes,
  which is exactly a hold.
- **Not proc.** proc(4) shows processes and is mounted by kbdfs, which fs
  mounts, so proc can't use `/data` or notices without a cycle in
  launcher's order. crashd comes after fs and notices, and proc stays what
  it was. proc gains what `/proc` is for: a stopped process is `Broken`
  (Plan 9's name) and `regs` gives the stopped threads' registers; both
  read what the kernel says, with no link to crashd.
- **What a crash records** (crash(6)): the process, every thread's general
  registers, the fault's type and address, the faulting thread's frames
  (the program counter, the link register where the architecture has one
  and the function never saved it, and the frame chain), and the mappings,
  which are linkmap(6)'s view of the loaded objects. Return addresses are
  `object+offset`: programs on the device are stripped, so symbols come
  from the build on the dev machine (BUGS).
- **A standard-format file with typed attributes**, so Tracker can query:
  `/data/crash/<n>` is text whose first line is an ndb(6) tuple line and
  whose sections are `[name]` lines; the attributes are `Crash:Kind`,
  `Crash:Program`, `Crash:Pid`, `Crash:Time`, `Crash:Fault`,
  `Crash:Address`, `Crash:Count` and, for the kernel, `Crash:Message`
  (the Settings/Clips idiom: D113, D117). A notice is posted through
  `/svc/notices/post` (`use notices optional`).
- **The hold.** The faulting thread stays in its exception, the process's
  other threads are suspended (`task_suspend`), for 30 seconds, or until
  `ctl release <pid>`, or the process is killed through proc(4). A
  debugger attaches by making a debugger exception channel on the process
  (the kernel's own attach, `ZX_INFO_PROCESS` `debugger_attached`); crashd
  sees the flag and holds without a limit until the debugger's channel
  closes. The post-mortem reads memory with `process_read_memory`,
  registers with `thread_read_state` and the thread's state with the report,
  all of which work on a stopped thread. V11's debugger is the first
  client; it needs nothing from crashd but to leave the process alone.
  When the hold ends the exception goes `tryNext` and the process dies as
  it would have: a machine without crashd behaves as before.
- **What repeated crashes cost** (the bound, a pure policy in
  `CrashPolicy.swift` with host tests): a crash with the same program,
  fault and program counter as the newest record, within 10 seconds of it,
  is not a new record, notice or hold: it adds one to `Crash:Count`; at
  most 4 processes are held at once, and a crash past that is recorded and
  released at once; at most 32 records and 4 MiB are kept, the oldest
  removed first; crashd's own crashes aren't recorded (it can't hold
  itself). A crash loop that restarts a service every second therefore
  writes one record, holds nothing after the first, and posts one notice.

### The kernel's panic record

- **Where: a RAM region the loader reserves, not a firmware variable or a
  disk.** UEFI variables are the firmware's and `docs/hardware` forbids
  writing them on the board; the kernel has no disk driver in the panic
  path and must not call firmware after ExitBootServices. RAM across a
  warm reset is what Linux's ramoops and Fuchsia's crashlog (a `ZBI_TYPE_
  NVRAM` / reserved range) both rely on; it is also where the hardware
  keeps the evidence for free. Nothing else says which reset kept it: the
  record carries a magic, a version and a CRC-32C of everything but one
  state word, so RAM that was cleared, or never written, or half written,
  reads as no record.
- **Where in RAM.** 128 KiB at 128 MiB above the lowest RAM address in the
  firmware's memory map, or the next 2 MiB when firmware holds it (up to
  eight, then at 64, 32 and 16 MiB): the loader claims it with
  `AllocatePages(AllocateAddress)` before it allocates anything else, so
  on one machine and firmware it is the same place every boot, and types it
  `CROI_MEM_CRASHLOG` (handoff v8: `crashlog`, `crashlog_size`, and the map
  entry) so the PMM never takes it and no process can map it. It isn't
  zeroed. If the firmware allocates differently between boots the record is
  missed, never misread.
- **What a panic writes**, from `panic()` after the console report and
  before the halt or reset: the message; for an exception, the frame as the
  console printed it (`ExceptionFrame.report`: the registers); the return
  addresses by the frame-pointer walk the sampler already has; and the last
  120 debuglog lines. It takes no lock and allocates nothing (a second
  panic inside is dropped), stores the magic last, and cleans the cache
  lines to RAM before the reset (a reset loses them).
- **The next boot.** The kernel (`PanicRecord.boot`) reads the region before
  the PMM and heap exist: a valid fresh record is printed to the console
  and marked shown (the one word the CRC leaves out), and copied into the
  boot data as a `CRSH` item. crashd takes it from there, writes
  `/data/crash/<n>` as a record of kind `kernel`, waits for the directory's
  sync, and only then calls `system_powerctl(CLEAR_CRASHLOG)`, so a boot
  that dies before the disk has it keeps it. Without a volume the record
  waits in the region. A newer panic replaces it and counts it in
  `overwritten`.
- **One mechanism per job.** `CLEAR_CRASHLOG` and the test panic are
  commands of `system_powerctl`, the call that already answers for the
  machine's power and for warm boot, and the boot data is the kernel's
  one way of telling user space what firmware left. `TEST_PANIC` is
  refused without `croi.debug_syscalls=on`, as `process_write_memory` is.
  No syscall is added: the 91 of D20-D38 stay 91.

### What the board does

Whether DRAM keeps its contents across the Orange Pi 6 Plus's PSCI
SYSTEM_RESET is measured, not assumed; the result and the fallback are in
this record's "On the board" below.

## Alternatives that lost

- **Crash handling in the kernel** (write the record when the exception is
  taken). It would need a file system in the kernel and would not hold a
  process for a debugger. The kernel already does the one thing only it can:
  stop the thread in its exception.
- **Hold in proc.** The launcher's order forbids it (above), and proc would
  gain `/data` and notices dependencies a status file doesn't need.
- **A reserved-memory node or a fixed physical address in the devicetree.**
  The loader would need a machine's table, and QEMU on amd64 has none; the
  firmware's own map says where RAM starts on every machine.
- **A disk write from the panic path.** The disk driver is a user program.
  A panic with the block driver's state unknown can't be trusted to write.

## Tests

- Host: CrashLogTests (the format, the CRC check value, every flipped byte,
  a writer that dies, a full region, replaced records), CrashDTests (the
  text, symbolization, frame walks including a leaf function's, the policy).
- QEMU (`boot-crash`, the cpu image on a disk): a program crashes and its
  record has the fault address and the backtrace; `Broken` and `regs` in
  /proc, then released; the hold ends by itself; repeated crashes stay in
  the bounds; a forced panic with `croi.halt_on_panic=false`, QEMU's reset,
  and the next boot's console and `/data/crash` show it, and the region is
  cleared.

## On the board

`board-test` passes with the record's code in the image (crashd runs, the
region is at `0x8a500000`, "no record", and `/crash/status` on the cpu image
says `volume yes`: `/data` is the NVMe's Taisce).

**The panic record did not survive a reset on the Orange Pi 6 Plus, as far
as this could be measured, and the design's first place for it fails there.**
With `esp-board-cpu` (`croi.debug_syscalls=on croi.halt_on_panic=false`) a
`vx cpu -c 'echo panic >/crash/ctl'` panicked the kernel; it wrote the record
(the same code that passes in QEMU), printed `resetting`, PSCI SYSTEM_RESET
ran, and BL2 ran again (`NOTICE: BL2: v2.7` follows the kernel's last line).
The board's boot order is FreeBSD's, and nothing here changes EFI variables,
so the next boot was FreeBSD's. From there, a minute after, `/dev/mem` read
zero at the region (`0x8a500000`, 8 KiB), and zero in each of eight sampled
MiB around it (`0x8a000000` to `0x8a000000 + 64 MiB`). The same all-zero
RAM was read after two reboots of FreeBSD itself (reads of unmapped physical
addresses, my own, hung it twice; it came back by itself), which had left its
data in RAM before the reset. So a reset through BL2 leaves zeroed RAM: the
firmware (BL2's DDR initialisation, or an ECC scrub) clears DRAM, and what
is in the reserved region doesn't reach the next boot.

What this leaves unproven: no VectraOS boot followed the reset (it can't
without a second BootNext, which only the owner can do from the firmware's
menu), so the loader's check wasn't shown failing on the board; and FreeBSD
ran for a minute before the read. The owner can settle it: panic the image,
BootNext VectraOS again after the reset, and read `crash log: ..., no record`
or the record on the next boot's console.

**The fallbacks** this decision proposed, and what became of the first (the
owner chose it, 2026-11-28; see "The panic warm boot" below):

- **Panic to warm boot, not to reset.** The kernel's own warm boot (D101)
  keeps DRAM. On `croi.halt_on_panic=false` the panic would warm-boot into a
  second kernel image held in reserved RAM (the crash-kernel idea: its ELF and
  a bootfs copied into reserved pages at boot), whose first boot publishes
  the record and then resets. A panic leaves the first kernel untrusted, so
  the second reads only the region and the handoff, which it does anyway.
  *Built; works in QEMU, not yet on the board.*
- **Or a place that survives a reset:** a SoC register or SRAM that the
  firmware doesn't clear (the Sky1's scratch registers, if the manuals name
  any), which holds a few words (a code and where in the log), with the text
  on the console.
- **Or NVMe from the panic path:** a raw write of the record to a block at
  the `taisce` partition's reserved tail by a panic-safe polled driver. It
  needs a second NVMe driver in the kernel, which D4's and the kernel's size
  budgets argue against.

Until then, a panic on the board is the console's report (the UART's), and
`croi.halt_on_panic` at its default stops the board with that report on the
screen and the UART.

## The panic warm boot (the owner's choice, 2026-11-28)

`croi.panic=warmboot` on the command line: after the record is written, the
panic warm boots into the next kernel instead of resetting, so the record
survives where a reset clears DRAM. It reuses D101's warm boot, not a second
way to start a kernel: `WarmBoot.boot` is now `prepare` (build the next
kernel: image, handoff, tables) and `jump`, and the panic uses the same two.

- **What it boots: the same kernel and bootfs.** A running kernel's image is
  relocated and written to, so a pristine ELF has to be kept. The loader
  keeps the file it read (handoff v9 `kernel_file`, `CROI_MEM_KERNEL_FILE`
  pages the PMM never gives out), only when the command line has the word. The
  bootfs is not copied: the original pages are overlaid again as `BOOTFS` in
  the next kernel's map, and Userboot takes an extra reference on the bootfs
  VMO so its pages can't be freed whatever user space closes. They are
  trusted to be as the loader left them (read only to every program; a CRC of
  107 MB at a panic would take seconds). **Cost, with the option:** the file
  (9 MiB) and the prepared image (9 MiB) and the handoff run with its tables
  (about 1.5 MiB), so about 20 MiB; without it, nothing.
- **Built ahead (`WarmBoot.arm`).** At the end of Userboot, and again whenever
  `CLEAR_CRASHLOG` empties the region, in ordinary context, the kernel runs
  `prepare` and keeps the result. The panic allocates nothing, takes no
  lock beyond `Ipi`'s, and has only to stop and jump.
- **When it may run, and what stops a loop.** Only when it is armed, and
  `arm` refuses while a record waits unpublished in the region (a panic before
  crashd has published the last one resets: a panic that repeats can't become
  warm boots that never reach crashd). A second panic, or a panic inside the
  jump, finds `entering` set and resets. The CPUs must stop (`Ipi.stopOthers`
  within 100 ms, arm64's off through PSCI): a CPU that doesn't means reset,
  since a running CPU would corrupt the next kernel. amd64's next kernel
  needs the boot CPU to be the BSP, so a panic on another CPU resets there
  (arm64 starts on any CPU). rv64 has no warm boot: the word does nothing.
  When asked for and not done, the panic resets even without
  `croi.halt_on_panic=false`: the opt-in means not to halt.
- **Opt-in, reset the default,** because the next kernel starts over devices
  that a panic couldn't stop (below) and over memory a panicking kernel may
  have damaged; a reset is the safe thing, and the board can't use this yet.
- **Hardware.** The kernel does what the warm boot does of itself: other CPUs
  off, ITS and SMMUv3 off, the caches' last writes. It cannot do devmgr's
  quiesce (supplies and drivers ended, bus mastering off, the GPU's MCU
  halted): that is user space, and a panic has none.

**Tests.** QEMU `boot-crash-warm` (arm64 here; amd64 for the gate): a forced
panic warm boots (no firmware: the loader's line doesn't come again), the new
kernel prints the record, crashd publishes and clears it, the kernel arms
again, and a second panic does the same: two records, no reset. boot-crash's
reset variant stays. No host test: the new code is the kernel's, and what is
pure (the record) is host-tested already.

**On the board: not working with devices running.** `esp-board-cpu-panic`
(`croi.panic=warmboot`, `croi.debug_syscalls=on`), a panic forced with
`vx cpu`: the old kernel printed `warm boot into the next kernel`, the new one
started (`croi kernel (arm64)`, image, paging, `memory:` lines) and the
hardware reset 20 ms after the last byte, in the middle of a line, three
times (BL2 follows at once; no panic message, so it isn't the kernel's own
reset). With `echo quiesce >/dev/reboot` before the panic, in the same rc
command, it worked: the new kernel printed `THE PREVIOUS BOOT PANICKED`,
crashd published the record to `/data/crash/1` on the NVMe's volume, and
`reboot` ended the run. Setting each SMMU's unmatched DMA to abort while it is
off (GBPA) did not help (the reset came earlier), so it was taken out again.
So some device left running makes the SoC reset: a DMA, an interrupt or an
error escalated by firmware (SError from an aborted PCIe transaction is the
suspect; not shown). **What would fix it** and is the owner's call: a
panic-time quiesce the kernel can do alone, which means devmgr telling the
kernel ahead of time what to write (a list of config-space and MMIO writes:
bus mastering off per PCI function, the GPU MCU's halt) or the kernel owning
PCI's bus-master bits; or asking devmgr to quiesce first when the panic is
one a running user space survives (the forced test panic, a driver bug), with
a timeout. Until one of these, on the Orange Pi 6 Plus `croi.panic=warmboot`
ends in a reset like the default, and the record is lost.
