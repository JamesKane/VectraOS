# D189. A USB stick is the removable disk of its host controller's sd(3) unit: the Bulk-Only Transport and SCSI run by the bus's thread under xhci, the unit's medium changing as the stick comes and goes, bound at `/dev/sdU<n>` for each controller (2026-11-28, V6g item 5)

A stick must be a disk the installer, the volume and a log reader find
beside the NVMe's (V6g's items 5 and 6). Disks so far were fixed at the
time devmgr bound their driver: a driver mounts one `sd` directory in its
tree, and devmgr takes a channel to it once and mounts it at
`/dev/sd<letter><n>` (D82, D106). A stick is plugged in later, and pulled
out.

## The decision

- **One removable unit for each xHCI controller.** xhci's manifest says
  `sd U`, and devmgr binds the `sd` of any driver that has the directive,
  not only a `block` one's, at `/dev/sdU0` for the first controller,
  `sdU1` for the second. The unit exists from the start: with no stick it
  is a disk of no sectors (`inquiry none`, `part data 0 0`), so the mount
  devmgr made never has to change. **`SdUnit` gets a medium that changes**
  (`change(to:)`): the disk and its partitions the unit serves now, the
  table read when the stick appears. A file opened on a stick stays on
  that stick: each session keeps the medium it was opened on, so a file
  of a stick that was pulled can never reach the next one plugged in; its
  requests fail with the device. This is one mechanism with one change to
  the one class (principle 1): a second kind of disk directory, or a
  devmgr that watches buses for disks, would be two.
- **One stick for each controller.** A second on the same controller (a
  hub) has no disk, and xhci's status says so. A controller's disks are
  its unit's one; more would be ghosts on every controller of a board that
  has ten, or a devmgr that binds as devices appear, which no other class
  needs yet. The count is the line to change when something does.
- **Bulk-Only Transport and the transparent SCSI command set (SPC and
  SBC), as the USB-IF and T10 give them: INQUIRY, TEST UNIT READY,
  REQUEST SENSE, MODE SENSE(6), READ CAPACITY(10) and (16), READ and WRITE
  (10) and (16), SYNCHRONIZE CACHE.** The USB Attached SCSI protocol is
  not driven: a device with both is driven as BOT, which every stick
  that has UAS also answers. A stick with several logical units has its
  first (LUN 0) only.
- **The bus's thread runs it.** One thread owns an xHCI controller's
  event ring, and a stick's transfers need the events, so a request is
  queued from any thread, the thread is woken (a packet of its own on the
  interrupt's port) and it runs one command of the oldest request, at most
  64 KiB, between the events it handles. Another thread running transfers
  would share the event ring through a lock and a broadcast of what each
  waiter's events are; a thread for each stick would do too. A long read
  holds up a keyboard for one command's time, a few milliseconds, never a
  whole request.
- **Errors are the specification's.** A stall is cleared (the endpoint
  reset in the controller, `CLEAR_FEATURE(ENDPOINT_HALT)` at the device)
  and the status read; a status that stalls twice, is invalid, has the
  wrong tag or says phase error, a command that stalls, and a failed
  transfer are reset recovery (the Bulk-Only Mass Storage Reset, then each
  endpoint's halt cleared) and the command is tried once more; a device
  that can't be reset is let be, its requests failing, until its port says
  it left. A check condition is read with REQUEST SENSE: a unit attention
  or not ready is tried again, a recovered error succeeds, write protect
  (sense key 7) turns the disk read only, a medium or hardware error is an
  i/o error.
- **Read only is the medium's.** MODE SENSE's write-protect bit, read when
  the stick is probed, or a DATA PROTECT sense from a write, is the disk's
  `readOnly`, which sd(3) turns into `permission denied`.

## What this leaves

A stick pulled out under a request's feet fails it after the transfer's
time (5 s, 20 s for a flush) or at once when the controller reports the
device gone; the port's change ends the disk. Hubs' ports power, UAS,
several LUNs and a card reader's empty slot (`no medium`) are not driven.
