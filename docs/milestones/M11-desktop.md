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
| terminal stream, terminal, vt, rc, multi-call commands, `man` over the page format (§3.13; [system](../design/system.md) §14) | guide viewer, C programs |
| deskbar, tracker (spatial windows, queries, file chooser, trash), preferences (§3.14) | notices, inspector, about, capture; `chords` and `master-stack` as separate plug-ins and `vt`/`drive` are "not named" in [scope](../architecture/scope.md), see Questions |
| settings service (system §16), plumber ([services](../design/services.md) §3.10) | app store, browser, editor |
| kit apps as modules with hot reload (desktop §3.11) | on-device compiler (system §11.14) |

## Needs

| From | What |
|---|---|
| M3 | launcher, manifests, process start, shared libraries |
| M5 | `session <command>` (runs rc once it exists), `push` |
| M8 | module reload, `vx reload` |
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
- Kit apps are a thin program plus modules, so reload needs no per-app work.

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
3. terminal and vt.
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

| Id | Title | Must settle | Reviewer |
|---|---|---|---|
| M11-1 | Toolkit and kit | structural identity, state ownership across frames and reload, layout, damage, handlers that call asynchronously, action and accessibility tree | Fable: an interface every app builds on |
| M11-2 | Terminal stream and jobs | ring and event layout, cooked and raw, resize, hand-over to a child, process groups and notes in the launcher, peer death | Fable: shared memory, and shared by console, gate, terminal and rc |
| M11-3 | Settings and grants | schema, layers and trial across restarts, watch, atomic lists; how preferences revokes grants through the trusted store; who may write what | Fable: trust |
| M11-4 | Plumber, chooser and file handles | who may send and read a port, starting through the launcher only, handle attenuation from chooser and drag | Fable: isolation (confused deputy, F-services-36) |

rc and the commands need no LLD: the grammar is given and the oracle checks it.

## Hardware sessions

| Session | The person |
|---|---|
| H11-1 daily use | works through a written script: shell, files, move to trash and back, query folder, preferences with a trial left to revert, lock |
| H11-2 looks and input | checks all six themes and high contrast at two scales; keyboard-only pass over menus and dialogs; us, uk and de layouts |
| H11-3 reload and budgets | keeps apps open while `vx` pushes an edited toolkit and an app module; then leaves the desktop idle; `vx` collects `term.key_*`, `app.first_frame`, `desktop.rss`, `idle.wakeups` |

## Exit: show

- QEMU: the scripted desktop tour driven through the action tree and injection ports, on arm64 and amd64.
- Board: the H11-1 script completes with no serial console help.
- A minimal kit app is at most 12 SDK calls (`app.sdk_calls`).
- Edit a kit app and the toolkit under running apps; state survives; a layout change migrates or is refused with a reason.
- Every command reachable by keyboard, checked over the action tree.
- Desktop budget rows (desktop §5) recorded.

## Risks and unknowns

- The widest milestone; breadth is what sank the original (F-decisions-21). The order above keeps something usable after each step.
- Reload depends on vestrac fingerprints and the linking model ([vestra-requirements](../architecture/vestra-requirements.md) V-09 to V-18), none built today.
- Text raster and theme resolution cost on CPU at 4K is unmeasured.
- rc's declared gaps (desktop §3.13) may grow once scripts are written.

## Questions

| # | Question | Recommendation |
|---|---|---|
| Q1 | [scope](../architecture/scope.md) reads `vt` and the window-manager plug-ins (chords, master-stack) as not in RC1, but desktop §3.13 makes `vt` the terminal's emulator and §3.14 lists the two providers. Confirm? | `vt` is built as the terminal's internal library, not a separate program; default chords and layout are built into the compositor; no separate providers in RC1 |
