# M8: Live change: high-level design

Process: [README](README.md). Design: [system §11](../design/system.md) (loading,
reload), [remote-loop §3 stage D, §4](../architecture/remote-loop.md),
[drivers §4.3](../design/drivers.md).

## Goal

A running machine takes a new module, service or driver without a warm boot, and
running processes take new code, in their modules and in the libraries they
share, while their state stays. A bad change is refused or undone, and the
session stays up.

## Scope

| In | Out (where) |
|---|---|
| module push: files to an exec overlay ahead of `/lib` and `/svc/hot` | `/svc/hot` for apps installed on a volume (M9) |
| restart or replace a service or driver with a pushed one, remote set included (R9) | replacing devmgr, launcher, userboot or the kernel (warm boot) |
| `Image.open`, `find`, reloadable images and their checks | unload, migration ([system §11](../design/system.md)); on-device compiler |
| generations of a library: `Images.changes` and `apply`, checks 7 to 10, statics kept in place, slots rebound in every process that has the library | a layout change under a running process; an interface change without rebuilding the users (both refused with the reason; restart) |
| `vx reload`: the check on the host before sending, the refusal report, `--restart`, the registry's generations | the compositor lamp (M10 shows it) |

## Needs

| From | What |
|---|---|
| M3 | the one loader, two-level binding, stamp and interface hashes, package homes, image registry, root-owned threads; libraries already built with slots and generation records; supervision and client reattach ([system §5.1](../design/system.md)) |
| M4 | instance end, stream freeze and reset |
| M5 | push, exec holder, session protocol, stamp check |
| M6, M7 | the board; not needed to start, all of it runs in QEMU first |
| Vestra | part C of [vestra-requirements](../architecture/vestra-requirements.md): V-10, V-12, V-13, V-17, V-18, V-20, V-22, V-28 to V-30, on top of part B's V-24 to V-27. These are [M0](M00-toolchain.md)'s, due during M5 to M7. Parts 1 and 2 below need none of them |

A module reloads by Vestra's rules (decision 33): no changeable or special
statics and no `@thread_local`, the state's type has its home outside it, and
there is no migration. A library reloads by generation (decision 2, the note on
33): the loader proves old and new agree on every type, signature and static,
binds new code to the old statics, and rebinds the slots of every image.

## Parts

| Part | How it fits |
|---|---|
| overlay | dev push holds MINT_EXEC ([system §11.6](../design/system.md)), one object per content hash. Mounted only by a namespace holder with the `push` right (§11.7). Gone at reboot |
| consistent set | `vx` sends every image whose content differs (§11.9, R10); a missing member is refused by check 3, not guessed |
| service restart | the supervisor starts the new image behind the same endpoint; clients reattach (§5.1). Each service says what is kept, rebuilt or lost (F-services-45) |
| driver restart | devmgr's instance end and rebind ([drivers §4.3](../design/drivers.md)); old image kept until the new one reports ready |
| remote-set member | a trial: restore unless the host reconnects within 30 s (R9). Covers the NIC driver, `net`, `factotum`, `gate`. These are static, so they are replaced whole, never reloaded |
| failed trial | restore the old image; if that fails, the watchdog resets to the base (R7) |
| module reload | [system §11.9, §11.11](../design/system.md): the host opens the new image beside the old, finds its functions and uses them; nothing is stopped or rewritten |
| library generation | §11.11: the root of each process that has the library checks the set, maps it beside the old, and rebinds slots between turns of the loop. `vx` checks on the host first and says what must restart instead |
| who is trusted | a loaded module has its host's whole authority. Pushed modules in trusted processes only with `push`, and `status` lists them so M10 can light the lamp (decision 18) |

## Order inside the milestone

1. Restart a pushed service, then a pushed non-remote-set driver (virtio-blk, NVMe).
2. Remote-set replacement with the R9 trial.
3. Overlay and library replacement by restart.
4. `Image.open` and `find`, then module reload with their refusals.
5. Library generations: one library under two programs, then the refusals,
   then the `vx` check on the host and `--restart`.
6. Board sessions.

1 to 3 are worth having even if the compiler items are late.

## Interfaces others rely on

| Interface | Used by |
|---|---|
| `Image.open`, `find`, the module path watch and the refusal report | M10, M11: programs keep `main` thin and their work in modules or a library of their own |
| `Images.changes`, `Images.apply()`, the `generation` event | every standard loop (dispatcher, kit); M11's toolkit, text and theme are edited under running apps |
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
- **M08-2 Reload**: merged into M00-2, library generations included; [system §11.9 to §11.11](../design/system.md).

## Hardware sessions

One visit, after everything has passed in QEMU; person present, warm-boot and
slot steps need no hand.

| Step | Person does |
|---|---|
| reload a module in a running service; edit a function body in a library that two running programs share and see both change; a layout edit refused with its reason, then applied with `--restart` | watches |
| restart `nvme`, then the NIC driver by push | watches; NVMe restart first proves the host memory buffer is taken back |
| push a NIC driver that fails to start; one that hangs; a `gate` that rejects all | watches for the 30 s restore; power-cycles if nothing returns, which is a finding |

## Exit: show

- A driver changes on the board with no warm boot and the session reconnecting.
- A broken NIC driver pushed, and the old one back with nobody touching anything.
- A running process takes a body change in its module and keeps its state; a
  change to the state's type is refused with the reason.
- **A function body edited in a shared library changes in every running
  program that uses it**, with no restart; a changeable static keeps its value;
  a thread whose loop never returns runs the new step.
- A layout change, a changed generic body and an unasserted trusted package
  are each refused on the host before anything is sent, with the processes to
  restart.
- One refusing image for each of checks 1-10, with a canary showing none of its
  code ran ([system §11.13](../design/system.md)).
- `reload.check_commit` and `reload.edit_to_run`, reported.

## Risks and unknowns

- The compiler items are the long lead and include a soundness one (V-17, stack
  need across images). Ask for them during M5; 1 to 3 go ahead.
- Library generations are a new design, unreviewed, and ask Vestra for more
  than its draft has (V-23 to V-30). If the compiler side is late, libraries
  change by restart until it lands; modules do not depend on it.
- How often real toolkit edits are refused (layout, generic bodies) is unknown
  until M11. `vx` counts refusals by reason (question 45).
- Calls through slots cost something on every call into and inside a library;
  `dl.slot_call` reports it.
- Before M10 and M11 there are few real programs: reload is proved on a service
  and a test program. Expect changes once apps use it.
- A replaced `net` or `gate` cuts the session it came over; the restore path is
  the only way back short of a reset.
- Whether interface hashes are the same on every build of the same source is
  unknown.

## Questions

**44** and **45** in [open-decisions.md](../architecture/open-decisions.md).
The design assumes the recommended answers.
