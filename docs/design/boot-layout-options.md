# Boot layout: two decisions before boards are installed

Decided 2026-12-31: A2 and B1, both implemented (decision 56). The text below is
as it was put to the owner. Both concern [platform §3 and §4](platform.md). The loader
and the on-disk layout are cheap to change now and expensive once a machine is
installed. Reported by the Vestra line from reading the code; checked here on
2026-12-31.

## A. One record write touches the directories every boot needs

**Measured** (QEMU, EDK2 firmware): a trial boot, which counts its try in the
record, changes exactly these sectors on arm64:

| Sector | What it holds | If lost |
|---|---|---|
| `\vectra\record.1` data | the record | nothing: the other copy is read |
| `\vectra` directory | both records, both slots, `node`, `store` | both slots and both records |
| root directory | `\vectra` and `\EFI` | the whole system, loader included |

The two directory sectors change because the firmware's FAT driver updates
timestamps. So two record copies do not protect against a write torn by a power
cut: each write rewrites what both depend on. amd64 also changed both FATs, for
the firmware's own `NvVars` file. The board's firmware has not been measured.

The record is written on a trial start, on a fallback and for `other`, not on an
ordinary start. That is the update path, where invariant 1 (always one complete,
committed slot) matters most. How likely a torn sector is depends on the medium:
low on NVMe, which usually writes a sector whole; higher on SD or USB.

| Option | What changes | Cost | Leaves |
|---|---|---|---|
| A1. Accept | nothing | none | invariant 1 does not hold against a torn write |
| **A2. Records in raw sectors** (recommended) | a small GPT partition of our own type holds the two records, far apart; loader and `update` write one sector with block I/O, and no filesystem | loader finds the partition (about 80 lines); `vx` image writer and installer create it; record location in platform §3 | the files are still FAT, but only `update` writes them |
| A3. Keep the files, write their sectors directly | loader reads FAT to find each record file's sector, then uses block I/O | a FAT parser in the program meant to stay smallest | the same, with more code in the loader |

A2 does not make `update` safe by itself: writing a slot changes FAT and
directory sectors. That writer is ours (M5), so it can write slot data without
touching the root or `\vectra` directories, which a test can check as above.

Moving the records into subdirectories does not help: the root directory is
rewritten whatever the path.

## B. A committed slot that cannot start is tried for ever

The loader gives up a slot whose boot stage **returns**, and starts the other in
the same boot. The stage does not return on its own failures: ACPI unusable, out
of memory, no place for the kernel and the rest call `panic`, which in the stage
is an endless loop. The loader's 60 s firmware watchdog resets, the record still
says committed, and the same slot is picked again.

| Option | What changes | Cost | Does not cover |
|---|---|---|---|
| **B1. The stage returns** (recommended) | the stage's panic calls `Exit` while boot services exist | a few lines in the stage; no format or loader change | a failure after `ExitBootServices`, including an early kernel panic |
| B2. B1, and count starts of a committed slot | the loader counts each start, the running system clears the count | a record field, and a record write on every boot (more of A's exposure) | a failure the system reports as success |
| B3. Accept | nothing | none | a person, or a remote hand, must step in |

With B1 the fallback can start a slot that was rejected: the loader does not look
at `spare`, so a failed trial that still verifies is taken. That is better than
nothing starting, if the loader says so; it should be the written rule either way.

B1 is in the slot's own boot stage, so it can also be done after boards are
installed. A2 changes the loader and the disk, so it cannot wait as cheaply.

## Recommended

A2 before the first board install, and B1 now. B2 only if a committed system
failing early is seen in practice.
