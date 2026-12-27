# Desktop: window system, toolkit, text, SDK, shell and apps

Specification for the rewrite. `[changed: F-desktop-NN]` marks a fix to the original (see `../extraction/findings/desktop.md`).
Confidence: **(c)** read in the original's code, **(d)** read in its docs only, **(i)** inferred or proposed here. Unmarked design text is (c)/(d) behaviour kept.
Source paths are relative to `/Users/jkane/Projects/OS/VectraOS`. Nothing was built or run.

---

# 1. Purpose and scope

| Component | Role |
|---|---|
| compositor (was Radharc) | owns screen and input; windows, stacking, focus, trusted prompt, lock, clipboard, drag, theme resolution |
| input service | one service for all input devices ([services §3.9](services.md)): one event stream (usage, text, modifiers, motion); owns keyboard layout and repeat `[changed: F-desktop-14]` |
| layout, chooser | replaceable provider processes |
| SDK | the app's only API to the desktop: loop, windows, surfaces, input, clipboard, routing, theme |
| toolkit (UI core + kit) | immediate-mode widgets over the SDK; menus, actions, accessibility tree |
| text | Unicode, OpenType, shaping, layout, raster, glyph atlas |
| shell and apps | rc, commands, terminal (with its emulator, the `vt` library), deskbar, tracker, preferences |

**First release candidate (RC1):** the Orange Pi 6 Plus with every base component and no GPU, NPU or VPU driver. The display engine is in; the compositor and toolkit render on the CPU. The Mali core, shader compiler and graphics APIs come after RC1. First programs: compositor, input, toolkit, text, terminal, rc, deskbar, tracker, preferences ([scope](../architecture/scope.md)). Remote sessions come before the desktop ([remote loop](../architecture/remote-loop.md)). Until the feature freeze no protocol or file-format version is enforced: compositor, SDK and apps are built together.

**Deferred** (reserve the protocol room, do not build `[changed: F-desktop-38]`): capture; notices (slips, drawer, histories); inspector, about, guide; video, camera, codecs beyond PNG; a plug-in framework beyond `loadable` images (system §11.8); studio (per-window capture, taps, encoders); game layer; ghost/agent actors; Windows/Linux guests; the V11+ apps of `docs/apps.md` (browser, editor, mail, office, media); theme effects, motion, per-theme icons and cursors (`docs/theming.md`, unbuilt) `[changed: F-desktop-39]`; a toolkit GPU renderer `[changed: F-desktop-22]`; bidi and complex scripts (§7). No C or C++ programs in the first version, only because Vulkan is delayed; this is revisited when Vulkan returns. Binary, wire and theme-file compatibility with the original: none.

Durable rules from the product docs that the first version must not block:

| Rule | Source | What to do now |
|---|---|---|
| Code is shared libraries and modules; it can be replaced in a running process | owner; plugins.md §2 | §3.11, system §11 `[changed: F-desktop-34]` |
| Live replace of a provider loses nothing (caller holds state) | D116, plugins.md | providers stateless |
| Exact record/replay: events are plain values in one order, time comes from events | plugins.md §2.3, game.md §9 | §3.2 `[changed: F-desktop-30]` |
| One actor model by named window; agents never use the user's focus or pointer; semantic tree before synthetic input | D175 | §4.9 `[changed: F-desktop-21]` |
| Capture grants are visible (lamp), secure surfaces come out black, zero CPU pixel copies | D210, studio.md | §3.6 (deferred) |
| Pointer lock with guaranteed escape, relative motion, exclusive fullscreen, gamepads | game.md, foreign.md | reserved in input and window state `[changed: F-desktop-15]` |
| No embedded scripting language; rc and files | apps.md, plugins.md | — |
| Effect class per IDL verb; structured exit and degraded reasons | ghost.md | IDL annotation reserved (i) |

---

# 2. Concepts and invariants

## 2.1 Compositor objects

| Object | Meaning | Lifetime / owner |
|---|---|---|
| Client | one app instance, identified by the badge the launcher minted for its grant record, never by program name `[changed: F-desktop-01]` | from launch to exit |
| Window | a surface with a **role fixed at open** `[changed: F-desktop-06]` | its connection; closes with it |
| Image | client memory the compositor reads | shared; released by a timeline |
| Present | layers + damage + timeline points for one configure | queued, shown, or replaced |
| Output | a monitor: id, place, size, scale, refresh | driver's; may come and go |
| Workspace | 1..9 (default 4); mode `space` or `tile` | compositor, persisted |
| View token | read-only capability naming a view; grants embedding only, no input | until the view closes |

**Window roles** (sum type): `normal`, `popup(owner, rect)`, `menuBar(owner)`, `view`, `desktop` (grant `shell`), `panel(edge: none|top|bottom, height)` (grant `shell`). Fullscreen, zoomed, tiled, hidden are *state*, not roles.

**Stacking** (bottom→top): desktop; menu-bar strip; normal windows; panels; a focused fullscreen window (covers panels); popups; trusted prompt and lock.

## 2.2 Invariants

1. No window draws over the trusted prompt or lock. Super-Space and Control-Alt-Delete reach no client, ever.
2. The compositor never blocks on a client: no calls out; all client-bound traffic is bounded and coalescable `[changed: F-desktop-07]`.
3. All window-system state has one owning thread. The frame thread takes an immutable frame snapshot; no shared big lock `[changed: F-desktop-08]`. The frame path is `@without(Alloc)` in Vestra terms (i).
4. A client image is read in place; it must be memory that cannot fault (not resizable, discardable or pager-backed).
5. An image is never drawn stretched. A present for an older configure is shown cropped.
6. Focus is handed over, never taken (§4.4).
7. A client sees only its own windows unless granted `manage`.
8. Security state (grants, lock flag, install records) lives where only the trusted path can write: a small trusted store outside the encrypted volume, writable only by the launcher `[changed: F-desktop-02]`.
9. Settings are the only persistent source of desktop preferences; the settings service ([system §16](system.md)) is their one owner `[changed: F-desktop-09]`.

## 2.3 Limits

| Limit | Value | Past it |
|---|---|---|
| windows per client (popups, views included) | 128 | `invalid` |
| images per window / per client; bytes per client | 64 / 256; 512 MiB (a buffer shared twice counts twice) | `unavailable` |
| one image | ≤128 MiB, ≤8192 px a side, or the renderer's limit | `invalid` |
| presents queued | FIFO: latency 1..3; mailbox: 3 | `noCredit` |
| client event queue | bounded; coalesced (§3.2) | latest state kept |
| clipboard entry | 1..16 representations, 16 MiB; `text/plain` 1 MiB; `secret` cleared after 30 s | `invalid` |
| display images per connection | must be ≥3 per output, no global 6 `[changed: F-desktop-17]` | — |
| window min content | 64×32 logical | grown to it |
| UI scale | 100..300 % in 120ths | clamped |
| theme text / package | 256 KiB / 16 MiB per face, 32 MiB, 128 files | refused |
| layout call | 50 ms (deadline on the event, §3.4) | layout dropped, frames kept |

## 2.4 Ownership notes for Vestra (i)

- An image handed in a present is a `linear` loan: it returns through the release timeline; the SDK should not let the client draw into it before then.
- Pixel memory is exposed as views (`MutSpan`) valid only between acquire and present.
- Grants (`windows.manage`, `shell`, …) are capability values the launcher hands in, not strings in a tree.

---

# 3. Interfaces

One typed IDL is the API. Text files exist only as read-only status and as a generated `ctl` adapter over the same verbs (one definition, one error set) `[changed: F-desktop-03]` (owner, §7).
One error convention: typed errors; refusals arrive, they are never silently dropped `[changed: F-desktop-33]`.

## 3.1 Compositor protocol

Errors: `invalid`, `noImage`, `unavailable`, `noCredit`, `unsupportedColor`, `denied`.

| Call | Semantics |
|---|---|
| `open(role, title, appState)` | returns window, event queue, **complete first configure** (logical size, pixel size, scale) |
| `update(windowState)` | one declarative struct: title, limits (resizable, zoomable, min), fullscreen, present mode + latency, drawn theme generation, accepted drag types, popup rect. The same struct re-creates the window after a compositor restart `[changed: F-desktop-32]` |
| `addImage(id, memory, w, h, stride, pixelTag, timeline)` / `removeImage` | one timeline, a kernel Counter ([kernel §3.6](kernel.md)), carries both acquire and release points; status `gone` tells either side its peer died `[changed: F-desktop-10]` |
| `present(configSeq, layers[{color\|image, rect}], damage: rects, acquirePoint, number)` | shown at first vblank after acquire is reached |
| `place(x,y)`, `startMove()`, `raise()`, `close()` | move clamps so the tab stays grabbable; `raise` obeys focus rules |
| `embed(token,id,rect)`, `move`, `unembed`; `viewToken()` | one shower per view |
| `chooseFile(mode, types, suggestedName)` | on the trusted path; reply is a confined file handle, never a path (read-only for open, writable for save) |
| `startDrag(entry)`, `acceptDrag(types)` | drag is separate from the clipboard |
| `requestFrame()` | one `frame` event answers it; no client-side estimate `[changed: F-desktop-05]` |

Pixel tag: transfer {srgb, linear, pq, hlg}, primaries {bt709, p3, bt2020}, alpha {opaque, premultiplied, straight}. First version composes sRGB/BT.709 and refuses others. Default: opaque sRGB `0x00RRGGBB`.

Window-manager protocol (grant `manage` for other clients' windows): `list` (bottom→top, with app, role, workspace, wanting), `move`, `resize`, `raise`, `hide`, `show`, `zoom`, `tile(part)`, `sendBack`, `askClose`, `showWorkspace`, `send(id,n)`, `setMode(n)`, `setLayout`, `layoutVerb`, `focusNext/Prev`, `openMenu`, `lock`, `passFocus(app)`, `watch`.

## 3.2 Events: one queue per client connection `[changed: F-desktop-04]`

One ring per connection in the system's one ring format ([kernel §3.11](kernel.md)), fixed-size slots with large payloads by reference, one doorbell; carries input and window events in one order. The system layer has one queue library for this (latest-wins state slots, counted edge events, one `lost` record), and this section is its model. (The original had a 256×40-byte input ring per window plus channel messages with a reader-reported `heard` flow control.)

| Class | Events | When the reader is behind |
|---|---|---|
| state (latest wins) | configure (size, pixels, scale, focused, menu-bar place, theme generation), frame, pointer position, moved, drag position, themeChanged | overwritten in place |
| edge (counted) | key down/up/repeat, button, wheel, close request, viewGone, drop, dragEnded, chosen, chord pressed, quit | overflow yields one `lost`; holder treats all keys and buttons as released |

Event = plain serialisable value `{payload, window, sourceTime, seq}`; `sourceTime` comes from the producer `[changed: F-desktop-30]`.

Key: HID usage, unshifted character, typed text, modifiers (shift, control, alt, super, caps), `repeat`, `injected`. AltGr is not Alt. Pointer: window-logical position **and** relative delta; buttons 1 left, 2 right, 3 middle; wheel notches.

`close(reason: user|restart|shutdown)` needs a reply: `closed`, `asking`, or `cancelled`. `quit(deadline)` gives services and apps time to save `[changed: F-desktop-24]`.

## 3.3 Frame pacing and presents

| Mode | At a vblank |
|---|---|
| FIFO (default) | oldest present whose acquire is reached; one per vblank |
| mailbox | newest drawn present; older ones replaced (no frame event, released at once, their damage merged into the survivor) |

`frame {presented, presentedAt, vblank, target, credits}`. No tearing mode. Hidden or covered windows are latched about once a second. Nothing changing: the frame thread sleeps.

VBlank clock: `origin + n·period`; each reported display latch moves `origin` to it; without reports use the mode's refresh, else 60 Hz. Latch lead is a tunable (original 5 ms, set from CPU compose of ~3 ms).

## 3.4 Providers (layout, chooser) `[changed: F-desktop-07]`

Provider connects and registers by name; the compositor **sends** requests as events with a sequence number; the provider **calls** `answer(seq, result)`. Late or wrong-seq answers are discarded; the compositor never waits.

- Layout: `arrange(area, windows[ids], focused, params) → rects`; `verb(v, …) → (order, focused, params)`. Sees ids and sizes, never titles or pixels. Holds no state; same name replaces (old one gets `retire`). Missing or late: windows keep their frames.
- master-stack params: `ratio` 10..90 (55), `masters` 0..9 (1); verbs focus next/prev, swap, grow, shrink, masters ±1.
- Default layout is built into the compositor, providers replace it (i) `[changed: F-desktop-66]`. RC1 has no separate layout or chord provider program (decision 40).
- Chooser (Tracker): `begin(id, view, mode, types, suggestedName, app)`, `cancel(id)`, `confirm(id) → file`.

## 3.5 Clipboard and drag

Held by the compositor (outlives the writer). One write path: `setClipboard(entry)`, committed whole or not at all `[changed: F-desktop-16]`. Read: only the focused client, and only after that window has had a key or press since focus. `secret` entries: not fed to history, cleared after 30 s. History reader (notices) needs grant `clipboard`. Terminal windows read through the same API with terminal's identity (note: any terminal window then reads it; record as a limit) (d). Drop data is readable by the target until its next input.

## 3.6 Shortcuts, prompt, lock

| Interface | Grant | Rules |
|---|---|---|
| shortcuts | `shortcuts`, user approval once/session/always | matched before focus, consumed incl. key-up; duplicate chord `invalid`; revocation closes |
| prompt | `prompt` | question `{ask: confirm\|key, app, answers ⊆ {once,session,always}, text ≤256 B, fields ≤8 (names ≤10 B, secret flag)}`; reply `once\|session\|always\|deny` + fields; closing withdraws |
| lock | `lock` | the client (factotum) says `ready(user)`, asks the unlock question, verifies the password itself, calls `unlock`; no ready client → cannot lock |

The prompt's wire form is a typed message, not rc-quoted words.

**Capture** is deferred. Reserved for it: grant `capture` with approval; per output, the last presented buffer handed read-only, not copied; ≤8 held per session; refused while prompt or lock is or was in the image; the holder shown by a lamp.

## 3.7 Settings used by the desktop

| Area | Keys |
|---|---|
| Appearance | Theme, HighContrast, Accent, Scale, MenuBar (`window`\|`screen`), overrides |
| Outputs | `<id>:Scale` |
| Keyboard | Layout (us, uk, de), RepeatDelay, RepeatRate (owned by input service) |
| Workspaces | Count, `<n>`:{Mode, Layout, Params, Theme} |
| Frames | per app: `workspace x y w h` |
| Chords | `<mods-key>` = action; user entries **overlay** defaults, explicit unbind `[changed: F-desktop-62]` |
| Lock | Minutes (default 10, 0 never) |
| Deskbar | Place, Clock24, Gauges, Pins; Recent (10 each, one owner) `[changed: F-desktop-61]` |
| Drawer | clip history limits |

Settings layers: saved, use-until-reboot, trial. The settings service owns the settings, the layers and the trial timer; the CLI sets and shows the effective value through it (d, D224). A trial (scale, user theme) reverts after 15 s unless confirmed, or on Escape. The compositor only asks and confirms, so a trial survives the client and a compositor restart.

## 3.8 Theme format and resolution

Text records (ndb): `theme`, `role`, `typeface`, `part`, `knob`, `parts`, `textscale`, `variant`. A *part* is one style: fill, stroke, border, radius, corner cuts, glow, materials (flat, bevel, gradient, stripes, checks, dots). Widgets draw their own marks.

| Value | Forms |
|---|---|
| colour | `0xrrggbb[aa]`, role, `$knob`, `role+N`, `role/N`, `@alpha` — at most one shade and one alpha, no recursion `[changed: F-desktop-43]` |
| metric | tokens derived from text size × scale; a theme may override; no hard-coded pixel unit `[changed: F-desktop-40]` |

Resolution order (later wins): built-in base → borrow chain (depth ≤4) → variant → user override file (one persisted layer: roles and knobs) → high-contrast records of the whole chain `[changed: F-desktop-41]`. Part fields inherit from the dotted parent; style lookup falls back by dots; `.held` derived; unknown role is magenta.

**Contrast floor** (checked on the final resolved theme): body and dimmed ink ≥4.5:1; disabled ≥2.0; link ≥4.5; controls, meanings, lamps, widget marks, resting edges of actionable parts, focus ring ≥3:1; focused window needs two cues (≥1.25:1); bevel ≥1.5:1.
**Failure policy** `[changed: F-desktop-42]`: a shipped theme that fails is reported by the build (it blocks no merge; decision 42 makes no gate of it); a user theme that fails is drawn and reported; one that does not resolve is refused and the previous stays. Under high contrast a failing result falls back to base HC *with user overrides reported as dropped*.
Shipped: platinum-indigo (default), graphite, neon-tab, nocturne, workstation, cassette; each with high contrast.

Distribution: the compositor (or a theme compiler process it runs, §4.10) resolves the stack and publishes one read-only memory image of the resolved theme plus a generation number; apps map it and re-map on `themeChanged`. Too large for the format → refused.

## 3.9 Icon format

Text `icon 1`, then `e FILL PCT FILLTO PCT STROKE PCT OP…`; colour roles none/edge/emblem/background; ops 0 move, 1 line, 2 cubic, 3 close; viewbox 32. Limits 64 KiB, 64 elements, 4096 numbers, coordinates −64..96 (c, `ui/core/lib/IconFile.swift`). Decode to premultiplied linear; no straight-alpha path `[changed: F-desktop-55]`.

## 3.10 SDK

| Area | Contract |
|---|---|
| Model | program owns `main` and loop; no app object. `wait(deadline, leeway)` / `poll()` return event batches |
| Async | every read, subscription (theme, route, settings, idle, window list) and IPC call in flight (`call_start`, [kernel §3.4](kernel.md)) is a source on the one loop; cancellable; resumed after server restart. No thread per subscription `[changed: F-desktop-31]` |
| Cross-thread | `wake()` coalesces; `post(msg)` ordered |
| Surfaces | two CPU buffers with `age` and a damage rect list; or external images with timeline, no copies |
| Present rule | present for a stale `configSeq` is refused `staleConfig` |
| Theme | `themeChanged` event |
| Routing | `route(message)` to plumber; `listen(port)` yields `routed`; stoppable |
| Focus | launcher `start` and `plumb` carry the caller's focus token; no separate `passFocus` call to forget `[changed: F-desktop-61]` |
| Restart of compositor | SDK reconnects, sends each window's state struct and images, replays last present; popups and views close; a window that fails to reopen is reported and dropped, not retried forever |
| Restart of any server | one rule, [system §5.1](system.md): reconnect and retry a side-effect-free batch once; revocation is a distinct event `[changed: F-desktop-60]` |
| Manifest | names the authority: `use`, `grant`, `mount`, `restart`, `export`, `loads` ([system §7.3](system.md)) |
| Size target | a minimal windowed app ≤12 SDK calls |

## 3.11 Hot reload

The mechanism is system §11.11 (the one loader). The desktop's use of it:

- A kit app is a thin program (`main` and the call that steps the framework's loop), the app's own library with the types of its state, and one or more `loadable` images (system §11.8). Their entry points are functions such as `update(state: inout S, events) → draw and sound lists`. An image has no state of its own: the host passes it in. All apps built on the kit get reload `[changed: F-desktop-26]` `[changed: F-desktop-27]`.
- **The toolkit, text and theme libraries reload under running apps.** An edit to a function body in one of them reaches every open app at its next turn, and the kit lays out and draws everything again. The same holds for the methods of an app's state types, which live in the app's library `[changed: F-desktop-73]`.
- There is no migration. A change to the layout of any type (a field of `S`, of a widget, of a private toolkit struct), to anything apps compile into themselves (a `public` signature or item, a generic or inlined body, a `const`), or to the initial value or name of a lasting `static`, is refused with its reason and takes a restart of the apps named (system §11.11). The kit writes an app's state out and reads it back across that restart if the app asks `[changed: F-desktop-25]`.
- So that the toolkit stays replaceable: the loop steps through a `public` function; widgets hold data and the toolkit calls behaviour, it does not keep its own `fn`s or closures in long-lived objects; generic and inlined functions are thin shells; theme values are immutable `static`s or files, not `const`s; no module-level `asm`, object files or linker script (system §11.11, rules for a library author).
- The loop treats a change to a `loadable` image and a library generation as event sources; it takes them between frames. No polling, no executable-memory grant in the app `[changed: F-desktop-29]`.
- A refused image runs no code; the old code goes on and the app shows why `[changed: F-desktop-28]`.
- The compositor, deskbar and tracker are built the same way, so the desktop can be hacked while it runs.

## 3.12 Program loading and runtime

- Shared libraries from the first version ([system §11](system.md)) `[changed: F-desktop-34]`. Original costs to beat: relocated writable pages 2.7 MB, bind 6–10 ms per kit app (d, D124).
- One position-independent format, one loader, one image registry with load events for debugger and trace `[changed: F-desktop-35]`.
- One user runtime, the root image: entry, start arguments, heap, stdio, threads, TLS, panic, `main`.

## 3.13 Shell and terminal

**Terminal stream (design first)** `[changed: F-desktop-57]` `[changed: F-desktop-58]`: a system-layer protocol, not a kernel object: two byte-stream rings plus an event queue, with raw/cooked mode, window size and resize. It can be shared or handed to a child. Interrupt is a note the launcher delivers to a process group, which is a launcher concept. rc does not relay descriptors through threads. The terminal is built on it. `vt`, its emulator, is a library inside the terminal, not a separate program (decision 40).

**rc** follows Plan 9 rc (grammar per `man/1/rc`): lists only; `^` and free carets; `$#x $"x $x(n) $x(n-m) $$x`; backquote and split form; `<{}` `>{}`; `|[n]`; `>[n=m]`; here documents; `if/if not/for/while/switch/fn/~/!/@/&&/||/&`; `$status` joined with `|`; flags `srdiIlxebpvV -c -m`.
Builtins: `. bind builtin cd echo eval exec exit flag pwd time rfork shift wait whatis attr`.
Kept deviations: environment is `/env` files (NUL-separated; `fn#name`); exit status is a string `name id: why`; no `rcmain`, `limit`, `umask`, `newpgrp`; programs are found on `$path` and each runs in its own domain.
Gaps to close or declare: `whatis` with no args; `fn` with several names; `|[n=m]`; `>[2=]`; `$` name characters; line editing and history (d).

Commands are one multi-call binary with 9front flags, messages and exit strings. The minimum tool set (at least `test grep wc sort sed read ns`) is fixed before any script is written `[changed: F-desktop-65]`.

**terminal files** `/wsys/N/{cons,consctl,kbd,label,text,wctl,wdir,winid,snarf,clip,surface}` and top `wctl` (`new`); `surface`: `lend(view)`, `size()`; 10 000 lines scrollback; closing a window ends its processes (asks first if a command runs). `kbd` runes come from the input event, not a fixed layout `[changed: F-desktop-14]`.

One `spawn(namespace, env, stdio, rights)` in the SDK for rc and terminal `[changed: F-desktop-59]`. One quoting module. One stats source, one process-status parser, one manual index (including installed apps) `[changed: F-desktop-64]`.

## 3.14 Desktop programs

Common pattern: one process; one loop; a read-only `status`; authority from the manifest; **no wakeups with nobody at the desk** (`idle` source: idle after 10 s without input or animation; animation = ≥5 presents in 1 s).

| Program | Responsibility | Interfaces / state | Limits, failure |
|---|---|---|---|
| deskbar | panel: menu, running and pinned apps, workspaces, gauges, clock, restart/shutdown | settings `Deskbar`, `Recent`; marks apps that are wanting | 4 corners or top/bottom bar; restarts on failure |
| tracker | spatial file manager, desktop, live queries, file chooser | plumb ports `folder`, `find`; folder attributes View, Frame, Columns, Sort, Place; trash with Origin and Trashed; queries are files | undo 200 ops; delete only on request, always asks; undo never deletes; move never replaces |
| terminal | §3.13, with `vt` built in | | |
| chords (built into the compositor in RC1, decision 40) | global Super chords → window-manager verbs; default set | `shortcuts` + `Chords` settings | Super-Space and C-A-D reserved |
| master-stack (not a program in RC1, decision 40) | layout provider; the default layout is built into the compositor | §3.4 | stateless |
| preferences | Appearance, Keyboard, Mouse, Deskbar, Grants; one manifest per area | Save / Use / Cancel; trials, held by the settings service | revoking grants goes through the trusted store |
| drive | scripted input and latency measurement | writes mouse and keyboard injection ports; steps move press click key type wait settle waitfor waitgone mark keydraw coldstart shot modeswitch; emits `budget` records | test images only |

Plumb rules and app links are declared in manifests, not appended at run time `[changed: F-desktop-63]`. Window frames are remembered through one API (`key → frame`); spatial folders use it with the folder as key (owner) `[changed: F-desktop-67]`. No test-only behaviour in shipped binaries `[changed: F-desktop-20]`.

**Deferred programs**, with what is already settled for them: *notices* (`post{title ≤80 B, body ≤400 B, lamp info|done|warn|fail}`; history; anchored to the compositor's free work area `[changed: F-desktop-23]`), *inspector* (processes from /proc, launcher and devmgr), *about* (machine facts), *guide* (hypertext manual; links never execute; plumb port `man`). Until guide exists, Help shows the manual page in a terminal.

## 3.15 Toolkit

| Topic | Design |
|---|---|
| Model | immediate mode over retained per-widget state; kit is a declarative layer above |
| Identity | structural ids stable across conditionals plus explicit keys; duplicates and hash collisions assert in debug `[changed: F-desktop-44]` |
| Frame | build → layout (pixels, text, percent, children, grow, strictness) → display list → damage as a small rect list (≤8) `[changed: F-desktop-11]` |
| Input | ordered event queue, hit-tested against the tree on screen; signals hovered, pressed, held, clicked, double (500 ms, 4 px), secondary. No per-frame edge flags `[changed: F-desktop-45]` |
| Surfaces | a frame may have several roots (window, menu bar, popups); no off-screen coordinate tricks `[changed: F-desktop-48]` |
| Structure | core (tree, layout, input, paint) separate from widget-owned state; history dies with its slot `[changed: F-desktop-46]` |
| Widgets | box, label, button, check, radio/choice, text field, text area, list, table (columns chooser and widths), icon field, scroll area, tabs, menus and context menus, menu bar, alert, help |
| Actions | declared once → button, menu item, key, script verb, accessibility action |
| Menus | standard menus and order owned by the kit; apps fill slots: File, Edit, Search, View, app, Settings, Help `[changed: F-desktop-50]` |
| Undo | one history type, one owner per document, before/after with groups, limit 200; Alt-Z / Alt-Shift-Z; tracker file operations use it |
| Alert | action left, destructive set apart (24 px), way out right; Escape = out; no initial focus |
| Handlers | may be asynchronous with busy/cancel; blocking work never runs on the frame `[changed: F-desktop-49]` |
| Accessibility | semantic tree (window, group, label, heading, button, toggle, textField, list, columnHeader, row, cell, menu, menuItem, scrollArea, image, alert, radio) with actions, **exported from the first version** and used as the UI test driver; compositor surfaces included `[changed: F-desktop-21]` |
| Renderer | CPU renderer, premultiplied linear light: the reference, and the only one in RC1; display list stays GPU-friendly (instanced quads: shape, coverage glyph, field glyph, image, gradient, bevel, stripes, checks, dots; clip table) |

**Interface rules that bind** (docs/design/hig.md; D229, D238, D239, D241):

1. Every command is in a menu; unavailable items dim, never vanish.
2. Return presses no button (except submitting the lock password); Space presses the focused one; Escape is the way out. Action left, way out right; destructive set apart.
3. Everything is reachable by keyboard; a radio group is one Tab stop; context menu on Menu key or Alt-Escape; checked automatically over the action tree `[changed: F-desktop-21]`.
4. The user owns theme, scale, contrast; apps do not.
5. Commands on Alt, control characters on Control, system on Super (owner: terminal Meta, §7) `[changed: F-desktop-56]`.
6. A held key repeats only to move.
7. A field has a context menu; Help opens the manual.

## 3.16 Text

| Stage | Contract | Hostile-input limits |
|---|---|---|
| Unicode | generated tables; UAX 14 breaks; grapheme and word boundaries | — |
| Itemise | by script, then font fallback per cluster, **before** shaping; script passed to shaper `[changed: F-desktop-51]` | — |
| OpenType | every read bounds-checked and fallible; unitsPerEm 16..16384; no CFF2, seac, collections | glyf composite depth <16, effort 2^16; CFF subr depth <11, effort 2^17, operands ≤480, subrs ≤2^18, FDArray ≤256; outline ≤64 em, finite; cmap ranges clamped, glyph < numGlyphs |
| Shape | GSUB/GPOS | effort 2^18+4096n; length ≤ max(16384, 64n); nesting 64; per-lookup 64n+1024 |
| Layout | one line breaker for labels, documents, alerts and the prompt `[changed: F-desktop-52]`; LTR only; APIs run- and cluster-based so bidi can be added | — |
| Positions | one cluster-aware text position type; cluster index built once per run and cached `[changed: F-desktop-53]` | — |
| Raster | exact-area coverage, flatness 1/128 | — |
| Cache | coverage atlas, quarter-pixel x below 32 px; MSDF 32 texels/em from 32 px; never evict entries the current frame uses; atlas sized from scale `[changed: F-desktop-47]` | — |

Size limits are enforced by the parser API, not by its caller `[changed: F-desktop-54]`. The parser is fuzzed.

---

# 4. Behaviour

## 4.1 Window management (space mode)

- Press selects (focus) at once; window rises on release without drag. That press is not delivered to the client; panels, desktop, menus, tabs, borders act on first press; wheel scrolls without selecting.
- Drag tab moves; snaps to output edges within 12 logical px. Double-click tab (500 ms) hides.
- Border drag resizes (corner zone 22 px in shipped themes). Frame follows the drag: each size and origin is taken with the client's first present of it; on release the last asked size applies.
- Zoom = the screen less the menu strip and panel. Tiles: halves, thirds, two-thirds, quarters; zoomed and tiled are one state; repeating restores; drag restores size.
- Tab right-click or Super-W: window menu (Hide, Zoom, Tile, Move to workspace, Send back, Close), drawn by the compositor, works for a hung client; dismissed by Escape, outside press, workspace/theme/output change, prompt or lock.
- New windows: centred on the pointer's output, then cascade (≤8 steps).
- Menu bars at top of screen (setting): each output reserves a strip; the focused window's `menuBar` surface is shown there with its last present; nothing trusted ever appears in it.
- Frame decoration: theme parts `window.tab`, `.tab.widget`, `.body` (border), `.grip`, `.shadow`; nine-slice from a small rendering; rings equal width on all sides at any scale.

## 4.2 Workspaces

Show one; focus returns to the last focused there; raising a window elsewhere switches. A window keeps its `space` frame while tiled; switching back restores exactly. Sending to another workspace takes its mode. Fullscreen, hidden, desktop, panel, view, popup are never tiled. Persist mode, layout, params, and per-app last frame.

## 4.3 Outputs, scale, unplug

- Driver chosen: first display device with an enabled output; else boot framebuffer (no latch reports, may tear). Set each monitor's preferred mode (firmware may scale a larger picture).
- Screen = outputs left to right, tops aligned.
- Output set changes (add, remove, mode) are one state transition handled live `[changed: F-desktop-17]`: new images; desktop/fullscreen/zoomed refit; tiled re-arranged; others keep distance to nearer edge and are clamped visible; pointer clamped; clients told.
- No image for the new size: keep the old size, log, retry on next change.
- Scale per output: explicit per output, else global, else auto = min(w/1280, h/720) rounded to 25 %, raised to EDID density (96 dpi = 100 %). A window is at the scale of the output holding most of it; moved, it keeps logical size and is re-configured. Logical↔device rounding: a logical size round-trips exactly.
- Driver restart: reconnect, new images, full recompose.

## 4.4 Focus (D246)

A client's new or self-raised window gets focus only if: nothing has it (or desktop/panel with no input since, or no input since boot); the focused window is the same client's; or the client holds a **pass** (single use, void on any user key/press or focus move) given by the focused client that has had input, or by a `manage` client. Otherwise it opens just below the focused window and is *wanting* (Deskbar marks it). Focus never falls to a popup. Super-Tab walks most-recently-used windows, then desktop, panels.

## 4.5 Trusted prompt

| State | Behaviour |
|---|---|
| waiting | notice at top names app (and asking client if different) and the request; screen not dimmed; input still goes to windows |
| active (Super-Space or click the notice) | modal, rest dimmed to ¼, keys and pointer only to prompt; a button needs down+up on it ≥500 ms after activation (keys likewise); Tab cycles, Space presses, Return presses none, Escape denies; Super-Space returns to waiting and wipes input |
| lock and file-chooser-for-focused-window | active immediately |

Order: allow buttons left, Deny right and apart. Drawn in fixed colours no theme reaches, with the normal text stack and a built-in face, scaled `[changed: F-desktop-13]`. Questions queue FIFO. A screen read shows it as black. When the prompt, lock or window menu takes input, every window gets `lost`.

## 4.6 Lock

Triggers: verb, C-A-D, `Minutes` idle. Locked: black plus unlock question; no window hears anything or reads the clipboard; chords off. C-A-D locked: clears the field. The lock flag persists in the trusted store, readable **before** any encrypted volume is opened `[changed: F-desktop-02]`. Encrypted volume locked: the passphrase question comes first and the compositor may serve only that prompt; boot continues for everything that does not need `/data`. New volumes are typed twice. `keyd` asks ([services §1](services.md), decision 22), through the trusted prompt, or on the console when no compositor is up; an `admin` session may also unlock (decision 39). Typed secrets live in one linear buffer, wiped on every exit path; the input service delivers secret input without retaining copies `[changed: F-desktop-19]`.

## 4.7 Input routing order

1. take-input notifications (prompt/lock/menu) → 2. C-A-D → 3. Super-Space → 4. locked → 5. active prompt (keys to chooser view except Escape) → 6. window menu → 7. press on waiting notice → 8. Escape ends a settings trial → 9. chords → 10. Escape cancels drag → 11. focused window (keys) / window under pointer (pointer).

Repeat: last non-modifier, non-lock key, after delay at rate, only to the window it went down in; ends on focus move, window close, prompt, lock, menu; repeats never count as user input and never trigger chords.

## 4.8 Failure and restart

| Failure | Result |
|---|---|
| client dies | its windows, chords, holders, pending questions removed |
| client stops reading | §3.2 coalescing; compositor unaffected |
| input or display source ends | reopen with backoff 100 ms → 5 s |
| GPU frame fails or >2 s (once there is a GPU renderer) | compose on CPU, new renderer at next frame, ≤3 times (count resets after 600 good frames), then CPU permanently |
| compositor restarts | SDK reconnects (§3.10); lock flag restored from the trusted store; settings and trials are still held by the settings service; clipboard lost |
| layout/chooser dies | frames kept; chooser request answers cancelled |
| theme unresolvable | previous theme stays |
| console running | hands the screen over at compositor start; takes it back if the compositor ends |

## 4.9 Automation and agents (reserved)

Observe and act by named window over the accessibility tree; `injected` input is flagged and never reaches trusted surfaces; never moves the user's focus or pointer (D175) (i).

## 4.10 Parsing hostile themes and fonts `[changed: F-desktop-12]`

The compositor does not parse theme text or font files. An unprivileged theme process resolves themes and rasterises the frame glyphs; the compositor maps the validated result. A built-in face and theme cover the trusted prompt and the no-volume case.

## 4.11 Clock and meter

Apps draw their own clock with a coalesced minute timer; the compositor has no clock face `[changed: F-desktop-18]` (owner: D114 chose the opposite to save a wakeup). A frame-rate meter stays a compositor debug overlay.

---

# 5. Budgets and checks

Limits are in the one budget table, [platform §5](platform.md). Each budget has a named check that can be run on demand `[changed: F-desktop-37]`. Until RC1 stabilisation they report and do not block a merge; only a broken build does. One structured result record per test; verdicts never come from grepping prose `[changed: F-desktop-36]`. This area's rows:

| Row | Check |
|---|---|
| `boot.desktop` | compositor logs once |
| `app.first_frame` | boot test + drive `coldstart` |
| `term.key_present`, `term.key_glass` | drive `keydraw` |
| `compose.cpu_1080p` | compose-cpu, on the board for RC1 |
| `wm.mode_switch`, `theme.switch`, `layout.replace` | boot test |
| `reload.edit_to_run` | system §11.13 |
| `idle.wakeups` | test counts `wakeups` |
| `desktop.rss` | board run |
| `app.sdk_calls` | source check |
| `theme.findings` | build (`theme check`) |
| `compose.gpu_1080p`, `compose.gpu_4k` | after RC1, with the Mali core |
| `game.frame_error`, `editor.steady` | later |

Test method: golden display lists and deterministic event replay with simulated time for UI; framebuffer pixel reads only for a few end-to-end checks, each on a single settled frame `[changed: F-desktop-20]`. Flaky tests are quarantined with an issue, not deleted `[changed: F-desktop-37]`. Run rc's 9front differential oracle on the target as well as the host, with a case per declared gap.

---

# 6. Hardware facts worth keeping

| Fact | Source |
|---|---|
| Boot framebuffer is write-combining: compose in a shadow, copy damage in runs, never read it | services/radharc/Main.swift header |
| Displays without latch reports (virtio-gpu, firmware FB) need a synthetic vblank; with reports (linlon: latch interrupt time) re-anchor to it. A 16.667 ms clock against a 59.954 Hz monitor drops to half rate every 21.9 s | D214, lib/VblankClock.swift |
| `present` returns at the display latch (up to a frame): never call it under state locks | Main.swift `showDirect` |
| Mali-G720 sampling in place (after RC1): row stride multiple of 64 bytes, uncached memory (GPU-written images only); others are uploaded. Express as allocator constraints, not protocol rules. A device that only reads attaches read-only (kernel §3.7) | man/4/radharc |
| Mali display export must carry map rights or `bti_pin` fails and scanout silently falls back to a 62 ms copy path | git log, Orange Pi fix |
| Mali max image 4096 | man/4/radharc |
| EDID base block byte 21 = width in cm; bytes 0,1,7 check the header | lib/UIScale.swift |
| Firmware may light a mode larger than the monitor's preferred one and scale it | roadmap item 21 |
| Start threads that follow outputs only after the desk and renderer exist | roadmap item 21 |
| On Orange Pi 6 Plus a 4K frame is memory-bandwidth bound (~25.5 GB/s clear); RC1 composes on the CPU, so measure 4K early | docs/performance.md |

---

# 7. Open questions for the owner

1. Typed IDL only, with a generated text `ctl`, or keep hand-written Plan 9 files as a first-class second API? (Recommended: typed + generated.) F-03
2. Scripts: LTR only in v1, or bidi/complex shaping in scope? F-51
3. Themable widget marks and metrics, or colours/materials only? F-39, F-40
4. Command modifier: keep Alt (and special-case terminal Meta) or Super? F-56
5. Compositor clock: drop it? F-18
6. Theme/font parsing out of the compositor, at the cost of one more process? F-12
7. Console shell and `tile` mode in v1? Console and terminal share one stream model either way. F-57, F-66
8. The D4 "first-party only" wording for toolchains, guests, model weights, patented codecs (plugins §11, ghost §13, foreign §10, studio §9): decide once.
9. On-device compiler for hot reload, or cross-build and push only? (Reload itself is in; only where the compiler runs is open.)
10. Window memory: one API or two? F-67
