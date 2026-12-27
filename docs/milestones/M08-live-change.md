# M8: Live change: high-level design

Process: [README](README.md). Design: [system §11](../design/system.md) (loading,
reload), [remote-loop §3 stage D, §4](../architecture/remote-loop.md),
[drivers §4.3](../design/drivers.md).

## Goal

A running machine takes a new module, service or driver without a warm boot, and
a running process takes new code without losing its state. A bad change is
refused or undone, and the session stays up.

## Scope

| In | Out (where) |
|---|---|
| module push: files to an exec overlay ahead of `/lib` and `/svc/hot` | `/svc/hot` for apps installed on a volume (M9) |
| restart or replace a service or driver with a pushed one, remote set included (R9) | replacing devmgr, launcher, userboot or the kernel (warm boot) |
| `load`, `watch`, `reloadPoint`, `reload`, `migrate`, `revert` | unload ([system §11.10](../design/system.md)); on-device compiler |
| `vx reload`, the refusal report, the registry's generations | the compositor lamp (M10 shows it) |

## Needs

| From | What |
|---|---|
| M3 | the one loader, two-level binding, stamp and interface hashes, TLS table, image registry, root-owned threads; supervision and client reattach ([system §5.1](../design/system.md)) |
| M4 | instance end, stream freeze and reset |
| M5 | push, exec holder, session protocol, stamp check |
| M6, M7 | the board; not needed to start, all of it runs in QEMU first |
| Vestra | hot-reload items of [vestra-requirements](../architecture/vestra-requirements.md): V-09 to V-13, V-17, V-18, V-21, V-22. M3's part B of the linking model is not enough: these are [M0](M00-toolchain.md)'s part C, due during M5 to M7. Parts 1 and 2 below need none of them |

Question **33** in [open-decisions.md](../architecture/open-decisions.md) decides
whether reload keeps carried statics, TLS and `migrate`. This page follows
system §11 as it stands; if 33 is accepted, migration and V-11 drop out.

## Parts

| Part | How it fits |
|---|---|
| overlay | dev push holds MINT_EXEC ([system §11.6](../design/system.md)), one object per content hash. Mounted only by a namespace holder with the `push` right (§11.7). Gone at reboot |
| consistent set | `vx` sends every image whose content differs (§11.9, R10); a missing member is refused by check 3, not guessed |
| service restart | the supervisor starts the new image behind the same endpoint; clients reattach (§5.1). Each service says what is kept, rebuilt or lost (F-services-45) |
| driver restart | devmgr's instance end and rebind ([drivers §4.3](../design/drivers.md)); old image kept until the new one reports ready |
| remote-set member | a trial: restore unless the host reconnects within 30 s (R9). Covers the NIC driver, `net`, `factotum`, `gate`. These are static, so they are replaced whole, never reloaded |
| failed trial | restore the old image; if that fails, the watchdog resets to the base (R7) |
| reload | [system §11.11](../design/system.md): check, map, quiesce, migrate, commit; the root does it |
| who is trusted | a loaded module has its host's whole authority. Pushed modules in trusted processes only with `push`, and `status` lists them so M10 can light the lamp (decision 18) |

## Order inside the milestone

1. Restart a pushed service, then a pushed non-remote-set driver (virtio-blk, NVMe).
2. Remote-set replacement with the R9 trial.
3. Overlay and library replacement by restart.
4. Reload with equal layouts; then migration and full quiescence; then `revert`.
5. Board sessions.

1 to 3 are worth having even if the compiler items are late.

## Interfaces others rely on

| Interface | Used by |
|---|---|
| `load[E]`, `watch`, `reloadPoint` and the reload report | M10, M11: programs keep `main` thin and work in a module |
| quiescence registration by the thread and fiber libraries (V-21) | every library with threads or fibers, from its first version |
| per-service kept, rebuilt, lost declaration | M9 to M12 services |
| overlay and loaded-module list in `status` | M10 lamp, RC1 |

M10 and M11 need these as built, so their designs can assume them.

## Findings to close

F-desktop-25, -26, -27, -29, -72, -73; F-desktop-28, -34, -35 (their reload half;
the load half is M3's); F-services-45 (restart survival, this milestone's proof).

## Low-level designs

| id | Title | Must settle | Reviewer |
|---|---|---|---|
| M08-1 | Replacing running services and drivers | overlay ownership and mounts; `push` right; who keeps the old image; ready and reconnect; R9 timer and restore, including when the session's own path is replaced; what each remote-set member loses; a driver that will not stop | Fable: executable authority and isolation; an interface every service meets |
| M08-2 | Reload: check, quiesce, commit, migrate | the tables read for checks 1-7; the compiler's note format; GOT and RELRO rewrite ordering against running threads; thread and fiber registry; migration ownership; retired-generation limits | Fable: concurrency and memory safety |

## Hardware sessions

One visit, after everything has passed in QEMU; person present, warm-boot and
slot steps need no hand.

| Step | Person does |
|---|---|
| replace a library in a running service; reload with a migration; a refused set | watches |
| restart `nvme`, then the NIC driver by push | watches; NVMe restart first proves the host memory buffer is taken back |
| push a NIC driver that fails to start; one that hangs; a `gate` that rejects all | watches for the 30 s restore; power-cycles if nothing returns, which is a finding |

## Exit: show

- A driver changes on the board with no warm boot and the session reconnecting.
- A broken NIC driver pushed, and the old one back with nobody touching anything.
- A running process takes a body change, then a layout change with `migrate`,
  keeping its state.
- One refusing image for each of checks 1-7, with a canary showing none of its
  code ran; TLS in threads older and newer than the load
  ([system §11.13](../design/system.md)).
- `reload.check_commit` and `reload.edit_to_run`, reported.

## Risks and unknowns

- The compiler items are the long lead and include a soundness one (V-17, stack
  need across images). Ask for them when M8's LLDs start; 1 to 3 go ahead.
- Carrying a `static` whose meaning changed but not its layout passes every
  check; `vx reload` lists what it carried.
- Before M10 and M11 there are few real programs: reload is proved on a service
  and a test program. Expect changes once apps use it.
- A replaced `net` or `gate` cuts the session it came over; the restore path is
  the only way back short of a reset.
- Whether fingerprints of unnamed types are stable across builds is unknown.

## Questions

None.
