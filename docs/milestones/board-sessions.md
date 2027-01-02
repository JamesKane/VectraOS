# M6 board sessions: what the person does

Design: [M06](M06-board-session.md). Board facts: the record in the original's
tree (`docs/boards/orangepi-6-plus/README.md`). `vx` runs each session from a
batch in `hardware/sessions/`, captures the console into `hardware/serial/`,
records results in `hardware/runs.tsv`, and stops where it needs a person. A
failed step skips the rest of its batch. Ctrl-C ends a wait that will not end.

## Before (on the Mac)

Build the three images **at one commit**, with no change between:

```sh
mkdir -p build/board
./vx disk opi build/board/a.img --esp build/board/esp
./vx disk opi build/board/b.img --stray
./vx disk opi build/board/r.img --release
```

The node key is made once, under `~/.config/vectra`, and this Mac is trusted.

Writing a stick **destroys what is on it**. Find it with `diskutil list`, then,
with its number for `N`:

```sh
diskutil unmountDisk /dev/diskN
sudo dd if=build/board/a.img of=/dev/rdiskN bs=4m
diskutil eject /dev/diskN
```

Serial: 3.3 V adapter on UART2 (header pin 1 TX, 3 RX, 5 ground), 115200 8N1,
`/dev/cu.usbserial-ABSCDIMD` on this Mac, one reader at a time. Start the batch
before powering the board.

## Session A: first light (stick `a.img`)

```sh
./vx board test opi hardware/sessions/a.batch serial=/dev/cu.usbserial-ABSCDIMD
```

Expect 12 cores, the SMMU at `b010000` up, or taken over where firmware left it on,
devmgr's function count over 4 segments, and a `net: address` line. Power-cycle after a hang and send the log.

## Session B: to a session (stick `b.img`)

```sh
./vx board test opi hardware/sessions/b.batch serial=/dev/cu.usbserial-ABSCDIMD
```

Passes when `status` answers, its `net:` line says `confined-by=iommu…`, and
the console shows `rge: DMA refused` with the node still answering after.

## Session C: base image and loop

```sh
./vx board test opi hardware/sessions/c.batch serial=/dev/cu.usbserial-ABSCDIMD
```

### Session C: the deploy

One host-OS (FreeBSD) boot, decision 36. The target is the partition named
`vectraesp` (1 GiB, on the Samsung 990 PRO at the last reading, 2026-11-29).
**Its contents are deleted. Touch no other partition.**

1. On the Mac: `scp -r build/board/esp jkane@BOARD:esp`
2. On the board, as root: `gpart show -l` and check that `vectraesp` is there
   and is the 1 GiB ESP.
3. `mount -t msdosfs /dev/gpt/vectraesp /mnt && ls -R /mnt`
4. Copy it off: `tar -C /mnt -cf /home/jkane/vectraesp.tar .`, bring the file to
   the Mac, and check that `tar -tf` lists it.
5. `rm -rf /mnt/*`, then `cp -R /home/jkane/esp/ /mnt/`
6. `efibootmgr -c -a -L "VectraOS base" -l /mnt/EFI/vectra/BOOTAA64.EFI`
   (FreeBSD puts a new entry first in BootOrder; `efibootmgr -v` shows it).
7. `umount /mnt`, take the stick out, `reboot`.

Back to FreeBSD at any time: pick it in the firmware's boot menu.

The disk has no slot-record partition, so the loader says `no record partition`
and starts slot a. `vx update` is not part of M6: the board has no disk driver.

### What the batch then shows

| Steps | Shows |
|---|---|
| boot, `status` | cold boot from NVMe; NIC confined |
| `push`, `run` | a program run over the session |
| warm boots to `r.img`'s kernel and back | a rebuilt image and back, no host OS; `vx` prints each time against the 5 s budget |
| `mute.cmdline` | an unconfirmed boot expiring and the watchdog's reset, back to the base |
| `panic.cmdline` | a panic on the serial capture |
| cable out, power cycle | the base image with nobody choosing anything |

## Last: the reset experiment

```sh
./vx board test opi hardware/sessions/experiment.batch serial=/dev/cu.usbserial-ABSCDIMD
```

Does RAM survive `SYSTEM_RESET2` ([remote loop §6](../architecture/remote-loop.md))?
`panic-record` returning the panic means yes. The other experiment there,
warm-booting a held base on panic, is not built.

## Afterwards

Bring back `hardware/serial/*.log` and `hardware/runs.tsv`. Also note: the port
LED, any hang and what ended it, whether the fan ran, and anything done that the
batch did not ask for.

## Only the board can show

QEMU has no SBSA watchdog, GIC-700, RTL8126, Sky1 PCIe or CIX firmware. The
watchdog's timing, turning cores off before a reset, the SMMU taken over from
firmware, and the NIC driver against the real chip have only host tests or none.
