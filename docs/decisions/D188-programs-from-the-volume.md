# D188. Programs from the volume: an installed app is `apps/NAME/` on fs's volume (its manifest, its program), which the launcher reads and makes runnable with the VMEX range it already holds for push and run; a file runs only if it is marked `Program:Executable`, a manifest there asks for less than bootfs's may, `start` takes arguments, and a tier 1 program links against bootfs's `lib/` (2026-11-28, V6g item 8)

An installed system's apps live on Taisce, not in bootfs (V6g). Four things
were missing: the launcher read programs and manifests from bootfs alone;
Deskbar listed only what the boot's manifests named; `start` took no
arguments (launcher(8) BUGS); and a program the cpu images push to
`volume/bin` replaced a bootfs service's program only when that service
restarted, never as an app of its own.

## What runs a file from fs

Bootfs programs load from bootfs's VMO, whose pages carry EXECUTE. fs gives
`memory(executable:)` only as a copy that can't run (D71, D151), and its
`map` is a read-only child of a file's VMO, again without EXECUTE. Making a
VMO executable takes the kernel's VMEX resource (`vmo_replace_as_executable`),
and no mapping is writable and executable outside a JIT reservation.

**No kernel change, and no new holder of the right.** The launcher already
carves a VMEX-only range from its system resource in the cpu images, for
push and run (D122's `reload` is the same range); it reads a pushed file's
bytes, copies them into memory of its own and makes that runnable, naming
it `push:NAME`. An app on the volume is started the same way, from
`apps/NAME/bin/PROGRAM`, named `app:NAME`. An image whose bootfs has
`etc/launcher/apps` (one line, `SERVICE PATH`: `fs volume/apps`) gives the
launcher the range, as `etc/launcher/push` does; only a push file also gives
it the `reload` grant. No mapping is writable and executable: the loader
maps a program's segments by their permissions as it does a bootfs one's.

Rejected:
- **fs holds VMEX and gives executable memory.** Every starter that asked fs
  for a file's memory could run any file on the volume, and fs would make
  runnable what a client of its protocol wrote: the right in the one service
  that stores what anyone writes. D71 rejected the same for the copy a
  starter makes. Here the one starter is the launcher, which already holds
  the right and decides what runs.
- **Mapping the file's own child executable.** The running code would change
  with a write to the file; a copy made at the start is what the process
  runs. (It costs one copy a start: a program's bytes through Node.)
- **A new syscall, or VMEX for every service that starts programs.**
  Nothing needs it; the launcher is the one that starts services.

## Who installs, who starts, who may run

- **A place and a name.** Apps are `apps/NAME/` of fs's `volume`: `manifest`
  and `bin/PROGRAM`, where the manifest's `program` names the file and its
  `service` is `NAME`. The launcher resolves them itself through fs's tree,
  by names it validated (no `/`, no `..`), so a request names an app, never
  a path: a file anywhere else on the volume is never read as an app.
- **Installing is a request to the launcher.** `install NAME` written to
  `/svc/launcher/ctl` reads the app's manifest and checks it; `remove NAME`
  takes a stopped one out. Writing files to the volume alone installs
  nothing, and holding `launcher` in a manifest (the cpu server's, Deskbar's and
  Tracker's) is what lets a process ask. At boot the launcher
  installs every app the volume holds, once fs answers, on a thread of its
  own (a locked volume doesn't hold the boot).
- **A manifest on the volume asks for less.** It must be an `app`, named as
  its directory, and may have `arg`, `env`, `use`, `mount`, `grant`, `srv`,
  `export`, `restart` and `preferences`: a program's own business and the
  trees of the services the image has. It may not have `resource`,
  `programs`, `jobs`, `tracing`, `info`, `reload`, `libraries`, `bootfs`,
  `bootdata`, `debuglog`, `launcher`, `clock`, `notegroup`, `shutdown` or
  `early`: hardware, boot data, other programs' memory and the launcher's own
  tree stay with bootfs's manifests. Uses are checked as bootfs's are (the
  service exists and exports, is no app). A name bootfs's manifests have is
  refused; an app that isn't running may be installed again, which reads
  the volume afresh.
- **Permission to run is a mark, `Program:Executable`.** The volume has no owners or
  modes: Node's stat carries typed attributes, not a mode. A boolean
  attribute `Program:Executable`, true, on the program's file says it may run;
  `install` and each start refuse a file without it (`denied`), and a file
  that is a directory. A file that arrived by `cp`, a send, a restore or an
  update isn't a program until someone writes the mark (`attr FILE
  Program:Executable true`, in rc). This is not an access control against whoever
  can write the volume, who can write the attribute too; it is a deliberate
  act separate from the bytes, which the launcher checks where it must
  make them run.
- **Starting is `start NAME [ARGS...]`**, the words after the name: the
  process's arguments are its name, the manifest's `arg` lines, then those.
  They are kept for the app's restarts (`restart NAME`, a policy's), and
  dropped by the next `start` of a stopped one. Deskbar passes none.

## Libraries

A tier 1 program of the volume needs bootfs's `lib/` shared objects (D124)
as any does, and finds them by name: the launcher keeps bootfs's `lib/`
entries and gives the loader a read-only slice of the image for each name it
asks, as the bootfs service does for a program rc starts (`ProgramEntry.libraries`).
The libraries on the volume are not looked at: an app carries its own code,
and a library's build ID is checked against the program's note as ever
(linkmap(6)), so an app built against another build of `lib/` is refused
until it is rebuilt. An app that wants its own library gets it in its binary.

## Pushed programs

A pushed build is still a bootfs service's program, used at that service's
next start. To keep a program as an app: copy it and its manifest to
`/data/apps/NAME/` (from a cpu session, `cp /dev/bin/NAME /data/apps/NAME/bin/NAME`),
mark it, and `install NAME`. After a reboot the launcher installs it again
by itself.

## Deskbar

Deskbar reads `/svc/launcher/apps` again whenever its menu opens, as well as
with each change of Radharc's window list: an app installed after the desk is
up is in the menu, and starts through `start` as bootfs's apps do.

## Limits, left in the pages' BUGS

- The mark isn't tied to the bytes: a file written after it is marked runs.
- An installed app's manifest may `mount fs/volume`, `use` any service the image
  has: installing an app is trusting it with those, as editing a bootfs
  manifest is, less hardware.
- A program is read and copied at each start (about the cost of a `cp`).
- Updates and rollback of apps wait (V6g).
- An app on the volume is started by the launcher only: rc's `/bin` still
  holds bootfs's programs.

## Not changed

The kernel, Zircon's rights (VMEX is the one resource that makes memory
run, held where it was), fs's protocol, and the one wire format (D6): the
launcher's ctl takes more lines, nothing else is a new mechanism (principle 1:
installing apps is the launcher's `start` over a second source of
manifests and programs, not a second launcher).
