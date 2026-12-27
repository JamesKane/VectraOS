# M8: Live change: high-level design

Process: [README](README.md). Design: [system §11](../design/system.md) (loading,
reload), [remote-loop §3 stage D, §4](../architecture/remote-loop.md),
[drivers §4.3](../design/drivers.md).

## Goal

A running machine takes a new module, service or driver without a warm boot, and
a running process takes new code while the state its host holds stays. A bad change is
refused or undone, and the session stays up.

## Scope

| In | Out (where) |
|---|---|
| module push: files to an exec overlay ahead of `/lib` and `/svc/hot` | `/svc/hot` for apps installed on a volume (M9) |
| restart or replace a service or driver with a pushed one, remote set included (R9) | replacing devmgr, launcher, userboot or the kernel (warm boot) |
| `Image.open`, `find`, reloadable images and their checks | unload, migration, carried statics, reloading a library linked with a program ([system §11](../design/system.md)); on-device compiler |
| `vx reload`, the refusal report, the registry's generations | the compositor lamp (M10 shows it) |

## Needs

| From | What |
|---|---|
| M3 | the one loader, two-level binding, stamp and interface hashes, package homes, image registry, root-owned threads; supervision and client reattach ([system §5.1](../design/system.md)) |
| M4 | instance end, stream freeze and reset |
| M5 | push, exec holder, session protocol, stamp check |
| M6, M7 | the board; not needed to start, all of it runs in QEMU first |
| Vestra | part C of [vestra-requirements](../architecture/vestra-requirements.md): V-10, V-12, V-13, V-17, V-18, V-20, V-22. M3's part B of the linking model is not enough: these are [M0](M00-toolchain.md)'s part C, due during M5 to M7. Parts 1 and 2 below need none of them |

Reload follows Vestra's rules (decision 33): a reloadable image has no
changeable or special statics and no `@thread_local`, the host owns the state's
type, and there is no migration.

## Parts

| Part | How it fits |
|---|---|
| overlay | dev push holds MINT_EXEC ([system §11.6](../design/system.md)), one object per content hash. Mounted only by a namespace holder with the `push` right (§11.7). Gone at reboot |
| consistent set | `vx` sends every image whose content differs (§11.9, R10); a missing member is refused by check 3, not guessed |
| service restart | the supervisor starts the new image behind the same endpoint; clients reattach (§5.1). Each service says what is kept, rebuilt or lost (F-services-45) |
| driver restart | devmgr's instance end and rebind ([drivers §4.3](../design/drivers.md)); old image kept until the new one reports ready |
| remote-set member | a trial: restore unless the host reconnects within 30 s (R9). Covers the NIC driver, `net`, `factotum`, `gate`. These are static, so they are replaced whole, never reloaded |
| failed trial | restore the old image; if that fails, the watchdog resets to the base (R7) |
| reload | [system §11.9, §11.11](../design/system.md): the host opens the new image beside the old, finds its functions and uses them; nothing is stopped or rewritten |
| who is trusted | a loaded module has its host's whole authority. Pushed modules in trusted processes only with `push`, and `status` lists them so M10 can light the lamp (decision 18) |

## Order inside the milestone

1. Restart a pushed service, then a pushed non-remote-set driver (virtio-blk, NVMe).
2. Remote-set replacement with the R9 trial.
3. Overlay and library replacement by restart.
4. `Image.open` and `find`, then reload with their refusals.
5. Board sessions.

1 to 3 are worth having even if the compiler items are late.

## Interfaces others rely on

| Interface | Used by |
|---|---|
| `Image.open`, `find`, the module path watch and the refusal report | M10, M11: programs keep `main` and the state types in the program and work in a module |
| per-service kept, rebuilt, lost declaration | M9 to M12 services |
| overlay and loaded-module list in `status` | M10 lamp, RC1 |

M10 and M11 need these as built, so their designs can assume them.

## Findings to close

F-desktop-25, -26, -27, -29, -72, -73; F-desktop-28, -34, -35 (their reload half;
the load half is M3's); F-services-45 (restart survival, this milestone's proof).

## Low-level designs

None is due for this milestone.

Notes, no LLD (the design page settles it, or a mistake is cheap to fix):

- **M08-1 Replacing running services and drivers**: [drivers §4.3](../design/drivers.md), [system §5.1](../design/system.md), remote-loop R9; a mistake costs a reset. Watch: overlay ownership and mounts, `push` right, who keeps the old image, the R9 timer when the session's own path is replaced, what each remote-set member loses, a driver that will not stop.
- **M08-2 Reload**: merged into M00-2; [system §11.9 to §11.11](../design/system.md).

## Hardware sessions

One visit, after everything has passed in QEMU; person present, warm-boot and
slot steps need no hand.

| Step | Person does |
|---|---|
| reload a module in a running service; replace a library by restarting it; a refused set | watches |
| restart `nvme`, then the NIC driver by push | watches; NVMe restart first proves the host memory buffer is taken back |
| push a NIC driver that fails to start; one that hangs; a `gate` that rejects all | watches for the 30 s restore; power-cycles if nothing returns, which is a finding |

## Exit: show

- A driver changes on the board with no warm boot and the session reconnecting.
- A broken NIC driver pushed, and the old one back with nobody touching anything.
- A running process takes a body change and keeps its state; a change to the
  state's type is refused with the reason.
- One refusing image for each of checks 1-6, with a canary showing none of its
  code ran ([system §11.13](../design/system.md)).
- `reload.check_commit` and `reload.edit_to_run`, reported.

## Risks and unknowns

- The compiler items are the long lead and include a soundness one (V-17, stack
  need across images). Ask for them during M5; 1 to 3 go ahead.
- A library that needs a changeable static or a thread-local cannot be in a
  reloadable image; a service built that way is changed by restarting it.
- Before M10 and M11 there are few real programs: reload is proved on a service
  and a test program. Expect changes once apps use it.
- A replaced `net` or `gate` cuts the session it came over; the restore path is
  the only way back short of a reset.
- Whether interface hashes are the same on every build of the same source is
  unknown.

## Questions

None.
