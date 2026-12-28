# M8: Live change: high-level design

Process: [README](README.md). Design: [system §11](../design/system.md) (loading),
[remote-loop §3 stage D, §4](../architecture/remote-loop.md),
[drivers §4.3](../design/drivers.md).

## Goal

A running machine takes a new program, library, service or driver without a warm
boot: push, then restart what uses it. A bad change is undone and the session
stays up.

## Scope

| In | Out (where) |
|---|---|
| push of images to an exec overlay ahead of `/lib` | installed apps on a volume (M9) |
| restart or replace a service or driver with a pushed one, remote set included (R9) | replacing devmgr, launcher, userboot or the kernel (warm boot) |
| a consistent set; `vx` reports which running programs still have old libraries | in-process hot reload (decision 47) |
| | the compositor lamp (M10) |

## Needs

| From | What |
|---|---|
| M3 | the loader and its checks, supervision and client reattach ([system §5.1](../design/system.md)) |
| M4 | instance end, stream freeze and reset |
| M5 | push, exec holder, session protocol, stamp check |
| M6, M7 | the board; not needed to start, all of it runs in QEMU first |

## Parts

| Part | How it fits |
|---|---|
| overlay | dev push holds MINT_EXEC ([system §11.6](../design/system.md)), one object per content hash. Mounted only by a namespace holder with the `push` right (§11.7). Gone at reboot |
| consistent set | `vx` sends every image whose content differs (§11.9, R10); a member whose interface hash does not fit is refused at load |
| service restart | the supervisor starts the new image behind the same endpoint; clients reattach (§5.1). Each service says what is kept, rebuilt or lost (F-services-45) |
| driver restart | devmgr's instance end and rebind ([drivers §4.3](../design/drivers.md)); old image kept until the new one reports ready |
| remote-set member | a trial: restore unless the host reconnects within 30 s (R9). Covers the NIC driver, `net`, `factotum`, `gate`, all static |
| failed trial | restore the old image; if that fails, the watchdog resets to the base (R7) |
| who is trusted | pushed images in trusted processes only with `push`, and `status` lists them so M10 can light the lamp (decision 18) |

## Order inside the milestone

1. Restart a pushed service, then a pushed non-remote-set driver (virtio-blk, NVMe).
2. Remote-set replacement with the R9 trial.
3. Overlay and library replacement by restart.
4. Board sessions.

## Interfaces others rely on

| Interface | Used by |
|---|---|
| per-service kept, rebuilt, lost declaration | M9 to M12 services |
| overlay and loaded-image list in `status` | M10 lamp, RC1 |

## Findings to close

F-desktop-28, -34 (their replacement half); F-services-45 (restart survival,
this milestone's proof).

## Low-level designs

None.

Notes, no LLD (the design page settles it, or a mistake is cheap to fix):
**M08-1 Replacing running services and drivers**: [drivers §4.3](../design/drivers.md),
[system §5.1](../design/system.md), remote-loop R9; a mistake costs a reset.
Watch: overlay ownership and mounts, `push` right, who keeps the old image, the
R9 timer when the session's own path is replaced, what each remote-set member
loses, a driver that will not stop.

## Hardware sessions

One visit, after everything has passed in QEMU; person present.

| Step | Person does |
|---|---|
| push an edited library and restart a service that uses it | watches |
| restart `nvme`, then the NIC driver by push | watches; NVMe restart first proves the host memory buffer is taken back |
| push a NIC driver that fails to start; one that hangs; a `gate` that rejects all | watches for the 30 s restore; power-cycles if nothing returns, which is a finding |

## Exit: show

- A driver changes on the board with no warm boot and the session reconnecting.
- A broken NIC driver pushed, and the old one back with nobody touching anything.
- A pushed library takes effect in a restarted program; a program built against
  other headers is refused with the reason.

## Risks and unknowns

- A replaced `net` or `gate` cuts the session it came over; the restore path is
  the only way back short of a reset.

## Questions

None open.
