---
name: board-run
description: Boot a build on the Orange Pi 6 Plus (CIX Sky1) from its FreeBSD and judge board-test's result. Use before merging any branch that touches a program board-test runs (vulkan-test, loinnir-test, gpu-test, compose-test, and every bound driver), even when the QEMU and Venus runs pass, and whenever the owner asks for a board run.
---

# Running on the Orange Pi 6 Plus

The board sits in FreeBSD between runs. A run copies our image onto its
ESP, sets our boot entry as the one-shot BootNext and reboots. The image
runs `bin/board-test`, which ends within 90 s with `board-test: passed`
or `board-test: FAILED, <n> checks`. The board then reboots into
FreeBSD. See `docs/boards/orangepi-6-plus/README.md`, "Booting VectraOS
on it".

Venus is not the board. `gpu-gaps` merged after passing only under Venus
and turned main red on the board (swizzled image views, R and B swapped
in input attachments).

## Running

1. Build the board's image:

       ninja -C build/arm64 esp-board

   A fresh worktree has no build tree. Reuse a configured one, or
   configure it as the main checkout is, and give the worktree a `.cache`
   symlink before configuring: a tree configured without it builds an
   image with no firmware, and the GPU and VPU checks fail for that.

2. Run it with `run_in_background`, then wait on the log's last line:

       BOARD_TAG=<branch> .claude/skills/board-run/board-run.sh build/arm64/esp-board LOG [BACKUP_NAME]

   The script's own output ends with `BOARDRUN DONE <status>`:
   - `passed` or `failed` come from board-test's last line;
   - `timeout` means no last line within 6 minutes;
   - `locked`, `no-board`, `copy-failed` and `deploy-failed` mean it
     never booted. A run first waits up to 15 minutes (BOARD_WAIT) for
     another run of this Mac to finish and for FreeBSD to answer, since
     a board in a VectraOS boot or rebooting doesn't answer ssh; so
     `no-board` means it stayed silent all that time. After a run it
     waits up to 10 minutes (BOARD_RETURN) for FreeBSD to come back.

   LOG gets the serial console. BACKUP_NAME keeps the ESP's previous
   `croi/` under that name, once.

3. A run whose `budget name=log.dropped` isn't 0 fails, whatever
   board-test said; the script says so, and says if it saw no such line.

   Judge the run by board-test's last line and by the summary lines the
   tests reprint at their end, for example loinnir-test's
   `core cases: N passed, M skipped`. The serial console drops lines, so
   a missing line in the middle proves nothing.

4. Report the commit the image was built from. If you commit after
   building, the run no longer counts for the merge.

## What the script handles, and why

- **Address.** The board is `root@opi6plus`, with
  `-o HostKeyAlias=192.168.0.19`. FreeBSD takes its address by DHCP, and
  the lease changes across boots (.19, .32, .16); the router's DNS
  follows it by name. A board that doesn't answer at an old address may
  be up at a new one: look it up (`dscacheutil -q host -a name opi6plus`)
  before calling it hung. On 2026-12-04 the name stopped resolving at all (`dscacheutil` gave nothing) while the board was up at .16 for hours, so three runs said `no-board` for a board that was fine: if the name gives nothing, try the last addresses with the alias (`BOARD=root@192.168.0.16`), or ask the owner, before calling it hung. The host key is the install's from .19, kept
  through the alias; a different FreeBSD once answered at .32 with other
  keys, so never connect without the alias. `BOARD` and `BOARD_ALIAS`
  override both.
- **Lock.** The lock is `/root/vx-board.lock`, holding host, pid, start
  time and tag. It is taken atomically. A lock is stale, and the script
  breaks it, when its owner is a dead process on this Mac or it is older
  than `BOARD_STALE_MIN` minutes (20; a run takes 11 at most). Any other
  held lock refuses the run with `locked`. A stale lock once cost a
  75-minute stall.
- **Console.** The console is COM2, the board's cuau2, on
  `/dev/cu.usbserial-ABSCDIMD` (`BOARD_TTY`). `listen.py` holds the
  descriptor open at 115200 8N1. On macOS, `stty -f` followed by `cat`
  loses the speed when stty closes the device, and records nothing.
- **Arrival times.** `LOG.times` has a line a read, `EPOCH OFFSET`: when
  the byte at OFFSET in LOG came. It times a reset: from
  `croi kernel: PSCI SYSTEM_RESET` to the firmware's `NOTICE:  BL2` was
  1 to 2 s, once 11 s. A reboot that ends at the PSCI line with no BL2 line within
  a minute is a hang in the reset, not an address change.
- **Boot entry.** `BOOT_ENTRY` defaults to `000A`, the VectraOS entry. It
  is never in BootOrder, so any reset returns to FreeBSD.

## What it doesn't cover

- **The desktop image** (`esp-board-desktop`) runs no board-test, so this
  script would report `timeout`. Judge a desktop run by its own end line.
- **glmark2's budgets** (`esp-board-glmark2`) are judged by its own last
  line: run it with the command in `docs/boards/orangepi-6-plus/gl.md`,
  "The budgets" (`BOARD_PASS="glmark2: budgets met"`, a 600 s deadline).
- **A hang before the watchdog starts** needs a power cycle, which only
  the owner can do. Say so plainly and stop. Don't poll the board for an
  hour.
- **Don't leave a board step for the owner to type.** If a check needs
  doing on every run, script it into the runner.
