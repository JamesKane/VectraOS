---
name: board-run
description: Boot a build on the Orange Pi 6 Plus (CIX Sky1) from its FreeBSD and judge what its console says. Use before merging any branch that changes what the board boots (the kernel, the loader, drivers, devmgr, the launcher, services, the desktop), even when the QEMU runs pass, and whenever the owner asks for a board run.
---

# Running on the Orange Pi 6 Plus

The board sits in FreeBSD between runs. A run copies our image onto its
ESP, sets our boot entry as the one-shot BootNext and reboots. The image
runs its tests and restarts, and the board comes back to FreeBSD.

The ordinary run is the `reboot` image, `build/arm64/esp-athanor-reboot`:
the kernel's checks, conformance, smpstress and desktop-test, then
`athanor: launcher: rebooting`, about a minute after the reset. It says
that also when a test failed, so that line alone is not a pass.

QEMU is not the board. `gpu-gaps` merged after passing only under Venus
and turned main red on the board.

## Before a run

- **Is the board free?** The owner takes it for other work and says so.
  While it is held, no run, no deploy and no ssh to it, by you or an
  agent. The memory `board-reserved-by-owner` has the latest word. If
  another session is running the board, ask it first.
- **The disks.** The board's NVMe disks hold the owner's volume and other
  systems. The script refuses an image that could write them
  (`check-disk-writes.sh`): one that names a partition, and one whose NVMe
  driver has no write gate, as builds of older trees have. The images that
  name the volume (`volume`, `volumedry`, `everydayvolume`) run only on
  the owner's yes to that run; `BOARD_MAY_WRITE` then takes the hash the
  refusal prints. Never set it without that yes, and never deploy by hand
  around the check. The steps are in
  `docs/boards/orangepi-6-plus/README.md`, "What Athanor may write".

## Running

1. From a clean tree at the commit to be judged, build the image and boot
   the same one in QEMU first. A hang on the board can
   need the owner's hand at its power:

       cmake --preset arm64
       ninja -C build/arm64 athanor-reboot-esp
       ctest --test-dir build/arm64 --timeout 300 -R '^athanor-uefi-boot-reboot$'

2. Run it with `run_in_background`, and wait for its completion
   notification:

       BOARD_TAG=<branch> .claude/skills/board-run/board-run.sh build/arm64/esp-athanor-reboot LOG [BACKUP_NAME]

   LOG gets the serial console. BACKUP_NAME keeps the ESP's previous
   `croi/` under that name, once.

3. Read the output's end: the tests' summary lines, any failure, then
   `BOARDRUN DONE <status>`:
   - `passed`: the last line came, and no failure is in the log;
   - `failed`: a check, a panic or a lockup, whatever came after it;
   - `timeout`: neither within `BOARD_DEADLINE` (6 minutes);
   - `reset-hang`: the console stayed empty for 100 s after the reset. The
     board is known to hang there, before any of our code: it says nothing
     of the image. It needs a power cycle, or the serial cable is loose;
   - `refused`: the disk check, above. Nothing was copied;
   - `no-console`: no serial cable on this Mac. Nothing was copied;
   - `locked`, `no-board`, `copy-failed`, `deploy-failed`: it never
     booted. A run first waits up to 15 minutes (BOARD_WAIT) for another
     run of this Mac and for FreeBSD to answer; afterwards it waits up to
     10 minutes (BOARD_RETURN) for FreeBSD to come back.

   desktop-test skips what needs keys, a pointer or a volume, and says how
   many. The serial console drops lines: a missing line proves nothing.
   `board-run.sh --judge LOG` judges a log again.

4. Report the commit the image was built from, and the counts. If you
   commit after building, the run no longer counts for the merge.

## Other images

`BOARD_PASS` and `BOARD_FAIL` are regular expressions for the last line and
for what fails the run; `BOARD_FAIL` replaces the default whole, so keep
`PANIC|lockup:` in it. `BOARD_DEADLINE` is in seconds.

- **The everyday desktop** (`athanor-everyday-esp`) ends when the owner
  restarts it from Deskbar, so the deadline is the session's length. It
  needs the owner at the screen and the power switch:

      BOARD_DEADLINE=3600 BOARD_FAIL='PANIC|lockup:|reboot failed|may still be running after the reset|the machine stays up' ...

- **The GPU's images** (`athanor-gpu*-esp`, `kernel/gpu.cmake`). After a
  restart nobody asked for, the GPU's firmware may still be running: cut
  the power before FreeBSD starts (the notebook, "The everyday desktop on
  Athanor"). `gpuprobe` has no firmware on purpose and says `gpuprobe:
  FAILED at firmware`, which the default counts as a failure.
- **`vx bench`** runs the `bench` image through this script itself.

## What the script handles, and why

- **Address.** The board is `root@opi6plus`, with
  `-o HostKeyAlias=192.168.0.19`. FreeBSD takes its address by DHCP, and
  the lease changes across boots; the router's DNS usually follows it
  by name. A board that doesn't answer at an old address may
  be up at a new one: look it up (`dscacheutil -q host -a name opi6plus`)
  before calling it hung. The name can stop
  resolving while the board is up, and the run then says `no-board`: look
  for its MAC with `arp -an | grep -i c0:74:2b:f9:42:34`, typed in zsh (in
  a bash script on this Mac arp's table comes out empty), and pass
  `BOARD=root@<address>`; or ask the owner. The host key is the install's from .19, kept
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
  the byte at OFFSET in LOG came. It times a reset: from the last line
  before it to the firmware's `NOTICE:  BL2` was 1 to
  2 s, once 11 s. No BL2 line within a minute is a hang in the reset, not
  an address change.
- **The copy.** A run can wait for the board while a build replaces the
  image. It copies the image's files first, checks the copy and deploys
  the copy.
- **Failures first.** The script once looked for the last line before it
  looked for failures: nx6, nx24 and nx25 (2026-12-22 and 23) were reported
  `passed` with a failed desktop-test check in their logs.
- **Boot entry.** `BOOT_ENTRY` defaults to `000A`, the VectraOS entry. It
  is never in BootOrder, so any reset returns to FreeBSD.

## What it doesn't cover

- **A hang of a program or a service** isn't ended by the watchdog, which
  the kernel goes on refreshing: the run says `timeout`, and the board
  stays in VectraOS. Like a hang before the watchdog starts, it needs a
  power cycle, which only the owner can do. Say so plainly and stop.
  Don't poll the board for an hour.
- **Don't leave a board step for the owner to type.** If a check needs
  doing on every run, script it into the runner.
