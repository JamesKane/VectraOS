# D202. The installed system updates its own ESP: the esp service is `fatfs --system` over the partition that holds the installer's files, a right of the cpu server alone; `update` writes new files beside the old and renames them; the installer sizes a new ESP for two copies; and an app of the volume linked against libraries that changed says `rebuild needed`, which is all the launcher does for it (2026-11-29, V6g; amends D186, D188, D192; touches D124)

An installed VectraOS had no way to change itself. The installer (D192)
wrote the loader, kernel, bootfs and command line to an ESP, and nothing in
the installed image mounted that ESP, so the first update of the board
needed FreeBSD's `mount_msdosfs`. The installer's ESP, 249 MiB, could not
hold a second bootfs (145 MB), so any update was an overwrite in place. And
an app of the volume linked against bootfs's libraries (D124, D188) was
refused after an update with a bare `process_start: -42`, until the person
guessed it needed building again.

System updates as a whole, with A/B slots, trial boots and a way back, were
still waiting for their trigger (roadmap, "Designs waiting for a trigger").
This is what has to be there first. **D204 is that design**: `update` here
is its path, and its beside-and-rename and in-place ways remain where there
is no room for a second slot (the board's ESP) or when `--no-slot` or
`--in-place` asks.

## 1. The ESP, mounted, and who may write it

**The esp service is `fatfs --system`.** fatfs(4)'s program, started by
`esp.manifest` as the service `esp`, serves the ESP of an installed system,
found rather than named. Which partition a machine booted from is not known
to the kernel (the handoff has no partition) and the installer's place for a
record would be the file on the ESP that has to be found first; so
`--system` looks, once devmgr says its devices are bound (`--bound`, as fs
waits), through the partitions of every fixed disk (not `sdU`, a stick's)
for the first FAT32 volume holding `EFI/vectra`, `croi/kernel.elf` and
`croi/bootfs.img`, opening each read only. Those are the files the installer
writes, so another system's ESP, which has none, is never opened for
writing, and nothing is recorded: the installed cmdline is the installer's
payload as it was built. Two installed systems on one machine are told apart
by nothing, which fatfs(4) says; the first found is served.

When none is found (an image started by `vx remote boot`, which the board
does between installed boots), the service answers all the same, with a
`status` that says so and no `volume`: a service that fails at boot stops the
launch of the whole system (the launcher starts each in order and throws),
and an image that has the manifest must start where there is no installed
system.

**The right is the manifest's `use`.** The esp service's tree is in the
namespaces of manifests that name it. Only the cpu server's does
(`use esp optional`, `mount /mnt/esp esp/volume create optional`), so the
ESP is where a cpu session is and in no other service's reach, and a cpu
session is where the keys the node pins are. An app of the volume asks for
its services in a manifest the person wrote on the volume, so the launcher
refuses, as it refuses `resource` and `bootdata`, an app that `use`s or
`mount`s a *guarded service* (`Manifest.guardedServices`, today `esp`):
`'esp' (a guarded service) isn't allowed in an app on the volume`. The ESP
holds the loader and the kernel; whoever may write it may replace the
system, so the write is a capability like the machine's reboot, not a file
anyone has.

**`update` replaces the files and says what it did.** `bin/update`
(update(8)) runs in a cpu session, the new files at `/mnt/term/root`, the ESP
at `/mnt/esp`. It replaces only the files named (`kernel`, `bootfs`, `cmdline`
and `loader`, which keeps the name of the one `.EFI` file of `EFI/vectra`
the boot entry names), sums each as it reads it, reads the ESP's copy back
and compares, so the source isn't read across the link twice. `vx update NODE
--from build/arm64/esp-board-desktop [--reboot]` serves the files as links,
runs it, prints its lines as they come, and says which apps of the node's
volume may need a rebuild. The same cpu link as `vx install`, with no
protocol of its own (one mechanism, D77's).

## 2. The ESP's size, and writing beside

The installer sizes a new ESP for **two copies of the system's files and a
margin** (`Plan.espMargin`, 64 MiB; at least 128 MiB, whole MiB): the board's
desktop is 364 MiB where 249 was. A future A/B update keeps the old copy in
the room this leaves; today it is the room an update writes beside the old.
The installer still uses an ESP that is there if it holds one copy and 4 MiB,
and says in its page that an update to it may write in place. A size given by
`--esp-size` is the person's.

`update` decides each file from the free space the esp service reports
(`UpdatePlan`, host-tested): where there is room for a whole new copy, a
megabyte over, the copy is written as `NAME.new`, read back, and every
`NAME.new` is swapped in after all are written, by two renames each (the old
to `NAME.old`, the new to `NAME`) and the old removed. Between the renames
the file is missing for the length of a directory write; a cut there leaves
a `NAME.old` the next `update` renames back, which it does first. Where the
room isn't enough for a file, it is written over the old and cut to length,
read back; `update` says `IN PLACE` and what that risks (a cut loses the old
copy, and nothing on that machine starts until another update from another
way in), and `--in-place` asks for it. FAT's rename to a name that is there
fails (`exists`), so it isn't an atomic replace; making it one would be a
change to fat32 for what A/B slots do better (a file name chosen by an entry
the loader reads), which is the waiting design's.

Rejected:
- **Writing in place always.** A cut in a 145 MB write was the likeliest
  thing to go wrong, and loses the system.
- **Recording the ESP in the cmdline.** The kernel's options go to the launcher
  as its environment, not to a service; a new directive to forward them is a
  mechanism for one value, and the installed cmdline would differ from the
  payload that the stick tests byte for byte.
- **The loader hands over its partition's GUID.** It knows its device path,
  and would have to put it on the kernel's command line or the handoff; that is
  a change to the loader and the kernel for what the files on the ESP already say.
- **A service of its own for updates, with a protocol.** A program in a cpu
  session already has the terminal's files, the ESP and the keys; nothing else
  would use the protocol (D77, one mechanism).
- **A capability as a file's mode.** The volume has no owners or modes (D188).

## 3. Apps after an update: say so, and stop there

An app of the volume is a program linked against bootfs's shared libraries by
their build IDs (D124). An update that rebuilds the libraries makes every such
app stale, and the loader refuses it (`process_start: -42`), which looked like
a crash. Three ways out:

1. **Apps carry their libraries.** An app's directory holds the `lib/` it was
   linked against, and the launcher gives its loader that. The libraries are
   shared so that every process maps the same pages (D124): a copy per app
   would hold the Swift runtime, the standard library and Foundation (~60 MB)
   again for each app, and keep an app running on a runtime the system no
   longer ships, with its fixes missing. It is a second way to find libraries.
2. **The launcher says `rebuild needed`.** The state of an app whose start
   the loader refused for the libraries is `rebuild needed: libraries changed`
   in `status`, `rebuild` in `apps`, a line in the log, and, in Deskbar, a
   dimmed `NAME (rebuild needed)`; `vx install --run` says it and exits 1.
   Installing it again (`vx install`, `install NAME`) clears it.
3. **`vx update` rebuilds the apps it can.** It runs on the dev machine, where
   an app's source may not be, and rebuilding is `vx build` of whatever the
   person's tree is; the update would have to know every app's build, and
   a machine with no dev machine in reach (the board by itself) has none.

**Chosen: 2**, the narrowest. It adds no way to find a library and no program
that guesses a build; it replaces a silent failure by the reason and the next
step, in the places a person looks (Deskbar, `status`, the log, the command
that was running). The cost is that the launcher learns of a stale app when it
refuses its start, so the first start after an update shows it: the check is
the loader's own, the one that refuses it, and a second check at install would
be a second one. `vx update` also prints the apps the node's volume has and
says they may need a rebuild. If apps ever have to survive an update without
their authors, the answer is a stable library interface, which Swift's
Embedded libraries don't offer (linkmap(6): "no promise of a stable interface").

## What it replaces

Nothing: FreeBSD's mount of the ESP, the owner's way until now, stays for a
machine that can't start. `vx update` is `vx install`'s neighbour (D188), the
esp service is fatfs (D186) started on the right partition, and the new check
is the loader's (D124) with its reason said.

## Consequences

- boot-install (arm64) installs build 1, which stays up with a cpu server, then
  updates it from the host: `vx update` puts build 2's four files beside the
  old (every file `beside`, none in place), `--in-place` puts the command line
  over the old; the host checks the new files are the build's, nothing is left
  beside, the other system's files, partition and table entries are as they
  were, and the disk alone starts build 2. An app of the volume that asks for
  the esp service is refused.
- boot-devloop installs an app linked against another build of a library, sees
  `rebuild needed` in status, apps and the log, and installs a matching build,
  which runs.
- Host: `UpdatePlanTests`, the installer's ESP size (`InstallPlanTests`), the
  launcher's guarded service (`LaunchTests`), Deskbar's entry, `InstallTests`.
- The board's ESP is 249 MiB, so its bootfs is written in place; a re-install
  (or a new ESP beside it) gives the two-copy room.
