# M11: Desktop (high-level design)

## Goal

The first program list runs on the board (decision 7): toolkit, text,
terminal, rc and its commands, deskbar, tracker, preferences, with compositor
and input from M10. The board is used at its own screen, and a kit app can be
edited while it runs.

## Scope

| In | Out |
|---|---|
| toolkit core and kit, menus, actions, accessibility tree ([desktop](../design/desktop.md) §3.15) | GPU renderer, bidi and complex scripts |
| full text stack (§3.16); themes, six shipped, high contrast (§3.8); icons (§3.9); PNG ([graphics](../design/graphics.md) §9) | theme effects, per-theme cursors, other codecs |
| terminal stream, terminal (with `vt` as a library inside it), rc, multi-call commands, `man` over the page format (§3.13; [system](../design/system.md) §14) | guide viewer, C programs |
| deskbar, tracker (spatial windows, queries, file chooser, trash), preferences (§3.14) | notices, inspector, about, capture; separate `chords` and `master-stack` programs, the defaults being built into the compositor (40); `drive` |
| settings service (system §16), plumber ([services](../design/services.md) §3.10) | app store, browser, editor |
| kit apps with `loadable` images and hot reload (desktop §3.11) | on-device compiler (system §11.14) |

## Needs

| From | What |
|---|---|
| M3 | launcher, manifests, process start, shared libraries |
| M5 | `session <command>` (runs rc once it exists), `push` |
| M8 | reload of `loadable` images and libraries, `vx reload` |
| M9 | volume, attributes, live queries, install records, grants |
| M10 | compositor protocol, SDK, prompt, shortcuts, text core, theme process, input |

## Parts and how they fit

```
settings ─┐            plumber ── launcher (start)
          v                ^
apps: kit -> toolkit -> SDK -> compositor
terminal ── terminal stream (rings + events) ── rc ── commands (each its own domain)
tracker ── fs queries, chooser ── compositor        deskbar ── launcher, stats
```

- The terminal stream is a system-layer protocol and is designed first; `gate`'s command session and the console use the same one (desktop §3.13; services §3.9).
- Every program follows one pattern: one loop, a read-only status, authority from its manifest, no wakeups when idle (§3.14).
- Kit apps are a thin program plus the app's own library and `loadable`
  images, so reload needs no per-app work. An edit to a function body in the
  toolkit, text or theme library reaches every running app
  ([system §11.11](../design/system.md)); a layout or interface change is
  refused with its reason and applied by restarting the apps.

## Interfaces others rely on

| Interface | Users |
|---|---|
| terminal stream, process group and interrupt note | M5 session (retrofit), M12 commands |
| settings read, write, watch, layers and trial | M12 (audio volume, keyboard, deskbar gauges) |
| plumb message and rules | tracker, terminal, apps |
| kit entry table `update(state, events)` and the action tree | apps; UI tests in M13 |
| chooser returns a confined handle, never a path | all apps |
| status files read by deskbar gauges (audio, power, net, time) | M12 publishes; deskbar shows what exists and hides the rest |

## Order of work

1. Terminal stream; rc and the minimum tool set (`test grep wc sort sed read ns`, desktop §3.13), tested against the 9front oracle on host then target. This works over a session before any window.
2. Toolkit core, then the kit; text completed; themes. Golden display lists with replayed events.
3. terminal, with `vt` inside it.
4. settings service, preferences.
5. plumber, deskbar, tracker.
6. Hot-reload passes, accessibility and keyboard checks, budgets.

## Findings to close

F-desktop-09, -11, -20, -21, -22, -23 (panel areas; notices deferred), -24,
-25 to -28 as used by the kit (mechanism is M8), -31, -36, -37, -38, -39, -40,
-41, -42, -43, -44, -45, -46, -47, -48, -49, -50, -55, -56, -57, -58, -59, -60,
-61, -62, -63, -64, -65, -66, -67, -68, -69, -73;
F-services-36, -46; F-system-115 (if M3 left a second lexer), -116, -118;
F-graphics-54, -56, -57, -58 (PNG only; -55 is the deferred JPEG).

## Low-level designs

| id | Title | Must settle | Reviewer |
|---|---|---|---|
| M11-1 | Toolkit and kit | structural identity, state ownership across frames and reload; what keeps the toolkit replaceable under running apps (the loop steps through a `public` function, behaviour is called and not stored as `fn`s in long-lived objects, generic shells are thin, the `generation` event redraws, no module-level `asm`, objects or linker script); layout, damage, handlers that call asynchronously, action and accessibility tree | Opus: an interface every app builds on |
| M11-2 | Terminal stream and jobs | ring and event layout, cooked and raw, resize, hand-over to a child, process groups and notes in the launcher, peer death | Opus: shared by console, gate, terminal and rc |

rc and the commands need none: the grammar is given and the oracle checks it.

Notes, no LLD (the design page settles it, or a mistake is cheap to fix):

- **M11-3 Settings and grants**: [system §16](../design/system.md), [desktop §3.7](../design/desktop.md). Watch: trials across restarts, revoking grants through the trusted store, who may write what.
- **M11-4 Plumber, chooser and file handles**: [services §3.10](../design/services.md), [desktop §3.4](../design/desktop.md). Watch (F-services-36): who may send and read a port, starting through the launcher only, handle attenuation.

## Hardware sessions

| Session | The person |
|---|---|
| H11-1 daily use | works through a written script: shell, files, move to trash and back, query folder, preferences with a trial left to revert, lock |
| H11-2 looks and input | checks all six themes and high contrast at two scales; keyboard-only pass over menus and dialogs; us, uk and de layouts |
| H11-3 reload and budgets | keeps apps open while `vx` pushes an app's `loadable` image, then an edited toolkit function, and sees every open app change without a restart; pushes a toolkit layout change and sees it refused with the reason, then applied by `--restart`; then leaves the desktop idle; `vx` collects `term.key_*`, `app.first_frame`, `desktop.rss`, `idle.wakeups` |

## Exit: show

- QEMU: the scripted desktop tour driven through the action tree and injection ports, on arm64 and amd64.
- Board: the H11-1 script completes with no serial console help.
- A minimal kit app is at most 12 SDK calls (`app.sdk_calls`).
- Edit a kit app's module under the running app; state survives; a change to the state's type is refused with a reason.
- An edited toolkit is picked up by restarting the app.
- Every command reachable by keyboard, checked over the action tree.
- Desktop budget rows (desktop §5) recorded.

## Risks and unknowns

- The widest milestone; breadth is what sank the original (F-decisions-21). The order above keeps something usable after each step.
- Reload depends on vestrac building SPEC §13.1 to §13.5 ([vestra-requirements](../architecture/vestra-requirements.md)), none built today.
- Text raster and theme resolution cost on CPU at 4K is unmeasured.
- rc's declared gaps (desktop §3.13) may grow once scripts are written.

## Questions

None. Decided (40): `vt` is a library inside the terminal; default chords and
layout are built into the compositor; no separate provider programs for them in
RC1.
