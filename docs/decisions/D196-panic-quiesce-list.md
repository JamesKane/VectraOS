# D196. The panic warm boot's quiesce list: devmgr registers with the kernel, ahead of time, the register writes that stop each device, through a resource it holds for each; a panic replays them before it jumps (2026-11-28, V6g item 12; amends D191)

D191's panic warm boot (`croi.panic=warmboot`) works in QEMU and does not
on the Orange Pi 6 Plus: with devices running the new kernel starts and the
SoC resets about 20 ms later; after devmgr's quiesce (`echo quiesce
>/dev/reboot`) it works. A panic cannot run devmgr's quiesce, which is user
space. D191 left the choice to the owner, who chose (2026-11-28) a list the
kernel holds and replays: this decision. D191 stands but for its last
paragraph ("On the board: not working with devices running"), which this
replaces.

## The decision

### The mechanism

- **One call, no new syscall.** `system_powerctl` (180) gains one command,
  `QUIESCE_SET` (13), under the power resource as `CLEAR_CRASHLOG` and
  `WARMBOOT` are. Its argument carries an array and a count (the audit's
  batched form, `docs/syscall-audit.md` section 3), and a handle, as WARMBOOT's
  carries three. The 94 calls stay 94.
- **A set per device, keyed.** A set is up to 8 operations under a 32-bit key
  chosen by devmgr. `QUIESCE_SET` replaces the key's set, or removes it with no
  operations. The list holds 128 sets (129 slots: a replacement is made beside
  the old set, published, and only then does the old one go, so a panic at any
  instant replays a whole set; operations are repeatable).
- **Format** (`croi_quiesce_op_t`, 32 bytes; `lib/quiesce`): `WRITE` stores a
  value; `UPDATE` reads and stores `(old & ~mask) | (value & mask)` (a PCI
  command register's other bits survive); `POLL` reads until `(read & mask) ==
  value`, 1 to 1000 us. Widths 1, 2, 4, 8, aligned, inside one page.
  Anything else, a reserved field set, a value outside its mask or width, a
  timeout where none belongs, is refused.
- **Bounds.** 8 operations a set, 128 sets, one poll at most 1 ms and all the
  polls together at most 20 ms: a replay's worst case is that plus the writes,
  and it is checked at registration, not at panic. Storage is 11 pages the
  kernel takes at the first registration; a panic allocates nothing and takes
  no lock.
- **Only what devmgr was granted.** The call names an MMIO resource handle; the
  kernel checks every operation's address against it (`Resources.validate`,
  the check that mints a child) and refuses what it doesn't grant
  (`ACCESS_DENIED`). devmgr makes, for each register, a resource for its 4 KiB
  page from the MMIO root it holds. The kernel maps that page when the set is
  made (device memory, shared with the driver that owns it), so the replay
  maps nothing.
- **The replay** runs in `WarmBoot.enterAfterPanic`, after the other CPUs have
  stopped and before the interrupt controller and IOMMUs go off and the jump.
  It prints `croi kernel: panic quiesce: N sets, W writes, P polls, T timed
  out, U us`. A poll that times out is counted and the replay goes on. A fault
  in it is a second panic, which resets, as every second panic does.
- **Lifetime.** A set exists as long as the thing it stops can be running.
  devmgr registers a PCI function's set when it enumerates it, and removes a
  function's set (key, no operations) if it goes. Bus mastering off is
  harmless on an unbound function, so an unbind needs no change; a device
  whose registers may be unreachable (powered down) has its set removed
  before the power goes and made again after it comes back (below).
- **Other paths unchanged.** `vx remote boot`, `reboot`, `poweroff` and the
  launcher's shutdown keep devmgr's own quiesce, which can ask drivers to stop
  their devices gracefully. The list is for the panic path only: a reset after
  a panic that isn't a warm boot doesn't replay it, and the reset hand-over
  (8e70f78d) doesn't need it, because it runs after devmgr's quiesce. A
  panic that resets (`croi.panic` unset) on the board might gain from it, but
  nothing measured says so, and it isn't done.

### What devmgr registers

- **PCI: bus mastering off for every function it enumerates**, an `UPDATE` of
  the 16-bit command register (offset 4) clearing bit 2, through the window's
  address. The owner asked for the functions it binds; all of them are
  registered, because devmgr's own quiesce, the one known to work on the
  board, clears all of them: firmware leaves bus mastering on in functions no
  driver binds (the boot NVMe's, bridges'), and the kernel can't tell which.
  Keys: `0x1000_0000 | bus << 8 | device << 3 | function`.
- devmgr's `enumeration` file says `bus mastering on at start: N` (read before
  any driver binds) and `panic quiesce list: N registered, M refused`.

## On the board

`esp-board-cpu-panic` (`croi.panic=warmboot croi.debug_syscalls=on`), built on
the Mac at ddbab564, with the GPU running (mali `on`): devmgr found 8 PCI
functions, 6 with bus mastering on when it found them, and registered 8
sets. A panic forced over `vx cpu` (`echo panic >/crash/ctl`), three times:
the kernel printed `panic quiesce: 8 sets, 8 writes, 0 polls, 0 timed out,
5750 us`, `warm boot into the next kernel`, the new kernel printed `THE
PREVIOUS BOOT PANICKED`, crashd published the record to `/data/crash/N`
(`kernel 1`), the new devmgr found `bus mastering on at start: 0` and
registered its list again, and `reboot` returned the board to FreeBSD. No reset
followed a jump. D191's three resets came with the same devices running, so
**bus mastering was the device left running that killed the next kernel**; the
GPU's MCU halt and the other writes the owner allowed for were not needed
here, and nothing was added for them: the list's format takes them
(a `WRITE` and a `POLL` through a resource devmgr holds for the GPU) when a
board shows one is.

The replay takes 5.75 ms for 8 sets on the board, almost all of it config
reads and writes through the ECAM (about 0.7 ms a function); a machine with
the 128 sets the list allows would take about 90 ms.

## What is left

- **A device that is not a PCI function** has no set: the GPU (an ACPI device)
  is left running, as the other platform devices are. If one needs a write
  (the GPU's MCU disable and soft reset are plain register writes and polls),
  the manifest would name them (`quiesce` lines in `driver.manifest`, offsets
  from the device's first region) and devmgr would register them when the
  device is `on` and remove them before it is powered down, since a register
  read after a provider cut the power is an SError (D169). Not built: no
  evidence asks for it.
- **A function behind a controller devmgr powers down** keeps its set; the
  replay reads its configuration space as the hardware answers.
- **A panic that resets** (no `croi.panic=warmboot`) doesn't replay the list.

## Alternatives that lost

- **The kernel owning PCI's bus-master bits**: a second owner of config space
  beside devmgr and the drivers.
- **Asking devmgr to quiesce first** (D191's second option): a panic is the
  state in which no user space can be trusted; it would be a timeout and a
  hope. It stays an option for panics a running user space survives, which
  the list doesn't exclude.
- **Per-device code in the kernel**: the kernel knowing the GPU's registers.
  The list is data devmgr owns.

## Tests

- Host (`QuiesceTests`, 15): the op's layout, order of replay, an `UPDATE` that
  keeps other bits, polls that time out or settle, every refusal (kind, width,
  alignment, page crossing, value and mask, timeout, grant, mapping), the
  8-operation and 128-set bounds, a replacement made beside the old set and
  keeping it on refusal, removal unmapping, and the polls' total.
- QEMU `boot-crash-warm` (both panics): the console shows the replay with its
  sets and no timed-out poll, and the next kernel's devmgr finds no function
  with bus mastering on and its list registered again.
- Board: see below.
