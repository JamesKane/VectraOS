# D187. The loader makes the system's boot entry when a request file on its volume asks: `\croi\bootentry`, one line (`place=first`, `place=last` or `list`), read before the kernel, acted on before ExitBootServices and removed; no other entry or order is changed (2026-11-28, V6g item 4)

An installed VectraOS has to start from its own entry in the firmware's
boot menu, not from a removable-path fallback that the next stick or
system may take. The kernel calls no firmware after ExitBootServices (the
kernel rules), and the installer, a program of ours running on the kernel,
has no variable services either. The loader is the one component with
both the firmware and our image, and it already reads the ESP, so it
makes the entry, when asked, and the installer's part is to write a file
(V6g item 3).

**Amended by D192** (the installer): a request may also say `target=GUID:\PATH`,
an entry for a file on another partition, and `next`, which sets BootNext to
the entry and resets. The stick's loader makes the installed system's entry
with them. Everything below stands.

## The decision

- **The request is a file, `\croi\bootentry`, on the volume the loader
  was started from.** ASCII lines; blank lines and `#` comments are
  ignored; exactly one of `place=first`, `place=last`, `list`. Anything
  else, a second such line, or a file over 256 bytes is malformed. A
  file, not a command line word: the command line is the kernel's
  (`cmdline` is copied into the handoff), the request acts once and is
  consumed, and the installer writes files already. One line and a
  fixed set of words, not a key-value language to grow: a second thing
  to ask for (a description, a command line for the entry) comes with a
  user, and with its page.
- **What the loader does, before ExitBootServices and before it reads the
  kernel**, so a request is acted on even when the rest of the boot fails:
  it makes a `Boot####` `EFI_LOAD_OPTION` (UEFI 2.10, 3.1.3), active,
  described `VectraOS`, with no optional data, whose file path list is
  the loader's own file: the device path of the loaded image's device
  handle followed by its `FilePath`, or its `FilePath` alone when that is
  already a whole path (firmware that starts an image from a boot option
  passes the whole path to it; one that makes up a path for the file it
  found, as for a removable medium's fallback, may give a file node
  alone: the library tells them by the first node being a file path
  node). It writes the option and `BootOrder` with the attributes
  non-volatile, boot services and runtime (7), and removes the request.
  It does not call `LoadImage`, read the entry back, or touch
  `BootCurrent`, `BootNext` or `Timeout`.
- **Placement is the request's: first or last.** First is an installed
  system's default. Last is for a machine where another system stays the
  default (the Orange Pi 6 Plus, whose FreeBSD is the home every board run
  returns to). The request says it each time because the installer knows
  the case; the loader has no default to guess wrongly. `BootOrder` is
  otherwise kept exactly: the other numbers keep their order.
- **A repeat reuses the entry, and moves it.** The entry is found by its
  file path list, in `BootOrder` first, then among the numbers from
  `Boot0000` up to the first unused one (a number is unused when
  `GetVariable` says `EFI_NOT_FOUND`); the number it has is the one it
  keeps, and a new entry takes the first unused number. A reused entry
  is rewritten only if its bytes differ from the loader's, and is put
  where the request says, whatever its place was: a request is an
  instruction, not a hint, and an installer that reinstalls with `first`
  gets the default back, one with `last` a system that stays behind. An
  entry for the file in neither place, beyond a gap in the numbers, is
  not found, and a second is made; that costs a menu line and nothing
  else.
- **Other systems are not touched.** No other `Boot####` is written,
  deleted or reordered; only the loader's own number moves in
  `BootOrder`. A `BootOrder` the loader can't hold (odd size, over 128
  numbers) is refused and left as it is: writing it back would lose
  entries.
- **Failure is reported, and the boot goes on.** Every outcome is a line
  on the console, `boot entry: ...`. A malformed request is reported and
  removed. A variable that can't be read or written, or a number space or
  device path that doesn't fit, is reported with its status and the request
  is kept, so a later boot tries again (`boot entry: request kept`);
  that the effect repeats is harmless, the entry being reused. A request
  the volume won't delete is reported (`request not removed`); the loader
  asks the volume whether the file is gone, not only the delete's status.
- **`list` is a request too.** It changes nothing and prints `BootOrder`
  and each entry in it, `Boot0008 active "VectraOS" \EFI\BOOT\BOOTAA64.EFI`:
  its number, whether it is active, its description and the last file name
  in its path. The QEMU test reads the result through it, a later boot of
  the same firmware variables, and a person on a machine reads what the
  firmware holds without changing it. It is removed like the others.
- **Without a request the loader is as it was**: it opens the volume,
  asks for one file that isn't there, and says nothing of it. A board's
  ordinary boot is unchanged.
- **The bytes are a library**, `lib/bootentry` (module `BootEntry`): the
  request's parsing, the device path joining, the load option, `BootOrder`'s
  edits and the variable names, over spans and `InlineArray`, no
  allocation, host-tested. The loader's `BootEntryRequest.swift` is the
  firmware around it, with the one pool block (8 KiB) it allocates and
  frees. The firmware's variable calls and a file's delete are two more
  `croi_efi_*` shims in `efi.h`, as every other call is (the amd64 ABI).

## What it replaces

Nothing: no entry was made before. The alternatives are the installer's
(no variable services in a Swift program on the kernel, and a runtime
driver for them is a second mechanism for one job), `efibootmgr` run from
another system (third-party on the device, D4, and the machine's
other system), and the removable-path fallback alone (not ours: another
stick or system takes it).

## Consequences

- The installer (V6g item 3) writes `place=first`, or `place=last` where
  it is told another system keeps the default, as `\croi\bootentry`.
  Its first use on the Orange Pi 6 Plus is supervised (V6g item 6); the
  board's `BootOrder` keeps FreeBSD first, and nothing here writes
  variables on it unasked.
- A volume that can't delete a file (a read-only one) leaves the request,
  which then acts at every boot; the entry is reused, so nothing grows.
- QEMU's virtual FAT drive keeps no deletion (the file is back at the next
  boot), so `boot-entry` rewrites its request before each boot and checks
  that the loader says it removed it.
- A firmware that rejects `SetVariable` from a loader (a locked variable
  store) never gets an entry; the console says why each boot until the
  request is taken away.
