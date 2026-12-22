# The launcher

Manifests, each service's domain and namespace, restarts.

## The launcher

`system/launch/lib` is the policy: it reads manifests (one directive a
line, documented at the top of `Manifest.swift`), starts each service with
only what its manifest grants, and restarts by policy. What a service is to
the kernel is the backing's, and there are two, which declare the same names:

- `native`, over Athanor: a service is a Domain, a PIE loaded by
  `user/lib/loader` with one copy of its code for every process
  (`SharedCode`), a fixed-address program by Sys's `Spawn.load`; its end is
  seen by watching the domain; its faults are calls on the launcher's
  endpoint (`Crash.swift`); `Trace.swift` is the sampler and `Power.swift`
  reset, off and the warm boot.
- `host`, over the frozen Croi Sys, for the host's tests alone.

A manifest's `device` and `framebuffer` are granted by a `DeviceBroker`
(`native/Devices.swift`): `understands` a match, `grant` functions to a
domain, `end` a grant, `quiesce` everything before a warm boot. The
launcher program's is `launcher/Bus.swift`, over devmgr's PCI library with
the root lease; the launcher itself never touches a device.

A process's start is its Startup (D65): its arguments (its service's name
first) and its namespace as PA_NS_DIR handles, each a Node channel named
in processargs's names table, with its union placement and `create` in
the info word. Its environment is its `/env` (D81): a group the launcher
serves, made from its manifest's `env` lines; `use env` grants
`/svc/env`, whose `new` makes another. An exporting service is given its
export's server end, and with `srv`, `/srv` and the board to post to
it. Every process is given the UTC page to read (D48), which the floor
maps; a `clock` service gets it writable too. A service reads it first thing:

    let start = Startup.current
    let ns = try Namespace(start)
    try tree.serve(start.export()!)

There is no Startup protocol and no `ready()`: an exporting service is
ready when it answers on its export, which the launcher asks, with no time limit (the answer, or the
service's end, comes), before starting what uses it; one that never answers is
`starting` in status and the log says so once. A process's `/svc` is a
tree the launcher serves for it, holding only the services it uses, each
forwarding to the service's current instance; after a restart, opening
the path again reaches the new one.

## Natively

`athanor/launcher` (`system/launch/launcher`) is the program userboot starts:
its programs are bootfs's `bin/NAME`, or a file by its path, its manifests
bootfs's `etc/manifests/*.manifest`, and it exits once every service whose
manifest says `until` has ended. It is a fixed-address program: userboot
loads no other kind. The kernel gives it no command line.
The bootfs service (`services/bootfs`, D71) serves the image as a tree; a
manifest that starts programs mounts its bin/ at /bin (`mount /bin
bootfs/bin`), and starts what it finds there.

## Apps on the volume (D188)

The native launcher doesn't build this part yet, nor `launcher/Push.swift`
(a cpu image's programs from the dev machine): the loader reads a program
from the boot image only, so `install` is refused there.

An image whose bootfs has `etc/launcher/apps` (`fs volume/apps`) installs
apps from fs's volume: `apps/NAME/manifest` and `apps/NAME/bin/PROGRAM`.
`launcher/Volume.swift` reads them through fs's tree and makes the
program runnable with the VMEX range push and run holds (a copy, named
`app:NAME`); `Launcher.install`, `remove` and `start` with arguments,
and `Manifest.volumeProblem`'s list of what such a manifest may not ask
for, are in the library and tested hosted (`VolumeTests`). A file runs only
if its boolean attribute `Program:Executable` is true. A tier 1 program finds
bootfs's `lib/` through `ProgramEntry.libraries`.

## Tests

`LaunchTests` (hosted) check manifests and their errors, what each process
is granted, unions, restarts and reconnecting through `/svc`, the
launcher's own tree, restart policies and `/srv`, with
`TreeService.swift`'s service. Natively, every athanor-uefi-boot test starts
its services through the launcher; desktop-test kills and restarts one and
reads `/svc/launcher`. Croi's boot-launch test boots the
launcher with `tests/native/manifests` (services `a` and `b`, which are
`bin/launch-service`, the same service) until `bin/launch-test` ends:
it reads every `/svc/*/status`, reaches `a` through `b`, kills `a` through
`/svc/launcher/ctl` and reaches its next instance by the same paths.
`tests/native/Apps.swift` puts `bin/launch-app` on the volume and installs
it, starts it with arguments, restarts it across fs's restart and checks
what is refused; boot-persist installs one in a cpu session and finds it
after a power-off.

## Invariants

- **An instance's end is keyed by its number.** A key in the supervisor's
  queue is `instance << 32 | service + 1`; one with instance 0 is a request
  (`start`, or `restart` of a service that isn't running), which starts it
  and ends nothing. An end whose instance isn't the service's current one is
  nobody's end (an instance a later start replaced), and is dropped.
- **Ready has no deadline.** `begin` starts the process, `awaitReady` waits
  for its export to answer, or to close, which its death does; `start` waits
  for what a service uses before it starts it, and for all at the end, so a
  silent service holds up its users. A supervisor's restart waits on a thread
  of its own, so the supervisor goes on. An instance that doesn't come to be
  ready, or whose users can't be reconnected to it, is killed and `failed`.
  Calls on an export once it has answered are bounded on the host
  (`exportTimeout`); Athanor's calls have no time limit.
- **A manifest replaced takes what it made.** `add` (an app installed
  again) and `remove` forget its /svc, its mounts' forwarders and the places
  they were recorded in the services it used (`forget`).
- **A volume app uses what its install record grants** (`apps/NAME/grants`),
  and nothing of `machine`, `launcher` or hardware.
- `restart`, `kill` and `end` act on the process under the launcher's lock;
  they refuse an app that was removed.
