# Findings: desktop (compositor, UI, text, SDK, shell, apps)

Paths are relative to `/Users/jkane/Projects/OS/VectraOS`. Abbreviations: **R/** = `services/radharc/`; `man4/radharc` = `man/4/radharc`.
Confidence: *verified* = read in code or in both doc and code; *suspected* = one side only or effect not reproduced. Nothing was run.
Entries 25–56 and 57–68 rest partly on helper agents' reading of the sources, not re-read by the writer of this file.

## Compositor and window protocol

### F-desktop-01
- kind: design mistake
- what: a client is its program name. "Two programs of one name are one client" (man4/radharc; `R/Main.swift:2344-2346`, `same($0.owner, client)`); frames, focus pass and image budgets key on it. Windows are also recognised by title or app string (`shell/deskbar/app/Ending.swift:51`, `shell/notices/Main.swift:374`).
- consequence: one instance can move, close and read drops of another's windows; misidentification.
- fix: launcher-issued unforgeable instance identity on every connection; app id for grouping only; each client gets its window ids.
- owner: no. confidence: verified.
- Verification (second reading, 2026-12-27): confirmed.

### F-desktop-02
- kind: design mistake (security)
- what: grants and the lock flag are plain attributes under `/data/Settings` (D113, D118; `R/Desk.swift:781`); terminal and shell mount `/data` with `create` (`shell/terminal/terminal.manifest:30`, `shell/rc/shell.manifest:30`). `Lock:Locked` sits on the possibly encrypted volume it is meant to cover (`R/Unlock.swift` header).
- consequence: any program with `/data` can grant itself `capture`/`shortcuts` or clear the lock flag before a compositor restart.
- fix: a store writable only by the trusted path, readable before volumes open; revocation goes through it.
- owner: yes. confidence: mounts and storage verified; write path confirmed; not reproduced.
- Verification (second reading, 2026-12-27): confirmed. A grant still needs the right declared in the manifest (as F-system-117). Clearing the flag works on an unencrypted volume; a locked encrypted volume forces the lock screen anyway.

### F-desktop-03
- kind: two mechanisms
- what: window verbs exist as text `ctl` and typed `Windows` protocol (man4/radharc "The same commands are radharc-windows(5)'s…"), plus terminal `wctl`; clipboard, drag, focus pass, theme and chooser drop are files while windows are IPC (`sdk/native/Snarf.swift`, `Route.swift`, `Theme.swift`); errors are typed throws, `Bool` or `nil`.
- consequence: two error models, two permission filters, new features pick one at random.
- fix: typed IDL is the API; any text `ctl`/status files are generated from it.
- owner: yes. confidence: verified.

### F-desktop-04
- kind: two mechanisms / design mistake
- what: input goes on a per-window 256-slot shared ring (`R/lib/WindowInput.swift`); window events go on channels with a bolted-on `heard(n)` flow control (D213) added after Radharc was killed writing to idle readers (roadmap item 17). The SDK can wait on only 31 windows while the compositor allows 128 (`man/2/sdk` BUGS vs man4/radharc).
- consequence: two queues, two overflow rules, no order between input and configure; popups can exhaust the loop.
- fix: one bounded ring per connection, state events coalesced, edge events with a `lost` marker.
- owner: no. confidence: verified.

### F-desktop-05
- kind: design mistake (compat cruft)
- what: size and scale are separate events (`configure` + `scaling`, `R/lib/UIScale.swift` `WindowUnits` exists to join them; the same `configSeq` arrives twice); opt-in calls `acceptScaling`, `acceptMenuBarPlace`, `drawnIn` for older peers; a `requestFrame` after `present` may get the SDK's estimate instead of the compositor's answer (`man/2/sdk`).
- consequence: ordering bugs, nondeterministic tests (git log: "a window's first configure and its scale may come in either order").
- fix: one atomic configure (logical, pixels, scale, focus, bar place, theme generation), returned at open; frame events have one source.
- owner: no. confidence: verified.

### F-desktop-06
- kind: design mistake
- what: roles are mutually exclusive flags set after open (`setRole`, `setPanel`, `dockPanel`, `setFullscreen`, `openView`, `openPopup`, `openMenuBar`); many refusals are "nothing happens" (man/5/radharc-window).
- consequence: invalid combinations handled case by case; silent no-ops.
- fix: role is a sum type fixed at open; fullscreen/zoom/tile are state; invalid requests return errors.
- owner: no. confidence: verified.

### F-desktop-07
- kind: design mistake
- what: the compositor calls out to providers (layouts, file chooser). The code needs `chooserLock`, `confirmLock`, a job queue and helper threads because the chooser's main thread may be waiting on the compositor (`R/Main.swift:327-336, 1319-1420`); the theme tree needs its own thread to avoid a mount deadlock (`R/README.md`).
- consequence: deadlock hazards, timeouts and threads as workarounds.
- fix: the compositor never calls a client; it sends request events and accepts `answer(seq)` calls.
- owner: no. confidence: verified.

### F-desktop-08
- kind: design mistake
- what: one `state.lock` is shared by the dispatcher, latch thread, desk worker, theme and settings threads (~100 `withLock` sites in `R/Main.swift`/`Desk.swift`); the present had to be moved outside it (`showDirect`); Settings are read under it at startup (roadmap component review 2026-12-13).
- consequence: input and presents stall behind unrelated work; rules live in comments.
- fix: one state-owner thread fed by messages; frame thread consumes immutable snapshots.
- owner: no. confidence: verified.

### F-desktop-09
- kind: two mechanisms
- what: theme, contrast, accent and scale can be set by `theme/ctl`, `ctl scale` or Settings; `R/lib/PendingWrites.swift` exists to stop a stale Settings read undoing a ctl write. Settings layers are encoded in attribute names, and `attr` writes only the saved layer (D224).
- consequence: races; CLI writes appear ignored.
- fix: Settings is the only store; other writers go through it; its service owns layering.
- owner: yes (layering). confidence: verified.

### F-desktop-10
- kind: two mechanisms
- what: a client image's acquire is a fence page counter or, after `followTimeline`, a separate timeline page; release stays on the fence; counters only add, so release is done by adding a difference (`R/Main.swift` `release`).
- consequence: two sync paths to test.
- fix: one timeline object per image/queue with settable monotonic points for both.
- owner: no. confidence: verified.

### F-desktop-11
- kind: design mistake
- what: damage is one bounding rectangle in both the scene (`R/lib/Scene.swift` `Rect.union`, `damage`) and the toolkit (`ui/core/lib/Damage.swift`). The toolkit compares quads only, so atlas content changed in place or a reordering may not damage (`UI.swift:643`; `ui/kit/platform/Run.swift:1020`).
- consequence: two small changes repaint the screen; possible stale pixels.
- fix: small rect list; include resource generation; diff ordered quads.
- owner: no. confidence: bounding box verified; stale pixels suspected.

### F-desktop-12
- kind: design mistake (security)
- what: the compositor parses theme files and opens every face in `/lib/fonts` and theme packages itself, in the process that owns input and the prompt (man4/radharc BUGS; D223 notes it is untested with damaged files).
- consequence: a hostile theme or font attacks the trusted path.
- fix: unprivileged theme process produces validated resolved theme and glyphs; compositor has one built-in face.
- owner: yes. confidence: verified (location); exploit suspected.

### F-desktop-13
- kind: two mechanisms
- what: prompt, lock, meter and clock fallback draw with the 8×16 console bitmap; all else uses outline fonts (man4/radharc BUGS; `R/lib/Prompt.swift:362` own wrap).
- consequence: security dialogs don't scale (1× at 150%), differ from the system.
- fix: same text stack with a built-in face.
- owner: yes. confidence: verified.

### F-desktop-14
- kind: design mistake
- what: kbdfs delivers runes; the compositor reads the keymap back to turn runes into HID usages, writes the layout into kbdfs, and a restarted kbdfs reverts to US unnoticed (man4/radharc and BUGS). terminal encodes `/dev/kbd` with `Keymap.us` regardless (`shell/terminal/Main.swift:466,477`).
- consequence: lossy round trip; wrong runes on uk/de.
- fix: input service emits usage + typed text + modifiers; owns layout and repeat; everyone consumes that event.
- owner: no. confidence: verified (terminal effect suspected).

### F-desktop-15
- kind: dead or unfinished
- what: no relative motion or pointer lock (`R/lib/InputEvent.swift` comment "no relative motion"); absolute positions are in boot-framebuffer pixels and rescaled (`pointerSpace`); no input coalescing.
- consequence: games, guests and drag beyond edges impossible; protocol change later.
- fix: relative deltas plus compositor-owned cursor; reserve lock with escape.
- owner: no. confidence: verified.

### F-desktop-16
- kind: bug / two mechanisms
- what: a client killed between representations commits the finished ones (man4/radharc BUGS); `snarf` and `clip/new` are two write paths.
- consequence: partial clipboard.
- fix: one call committing a whole entry.
- owner: no. confidence: verified from BUGS.

### F-desktop-17
- kind: dead or unfinished
- what: six display images per connection, so a fourth output shows nothing; outputs coming or going are logged and ignored until restart (contradicts D120's hotplug event); client images never scanned out; no capture frame on direct-scanout Mali (man4/radharc body and BUGS). Display protocol keeps `attach`, documented "Always unavailable" (man/5/display-device-display).
- consequence: multi-monitor is half built.
- fix: output-set change is a normal state transition; per-output image allocation; drop `attach`.
- owner: no. confidence: verified from docs.

### F-desktop-18
- kind: design mistake
- what: the compositor draws the Deskbar clock (`showClock`, faces rendered on its thread, minute timers) to save the app a wakeup (D114); UTC only.
- consequence: app policy and font rendering inside the compositor.
- fix: the app draws it with a coalesced timer.
- owner: yes. confidence: verified.

### F-desktop-19
- kind: design mistake (security)
- what: a volume passphrase passes through key events and a message the compositor cannot overwrite (man4/radharc BUGS).
- consequence: secrets linger.
- fix: secret-input mode end to end: linear buffers, wiped on every path.
- owner: no. confidence: verified from BUGS.

### F-desktop-20
- kind: design mistake (test)
- what: production binaries carry test hooks: `pixel` and a very long `status` in the compositor; `PREFS_TEST` resets the user's settings (`shell/preferences/Main.swift:71`); `TRACKER_TEST` seeds and trashes files (`shell/tracker/Main.swift:401,448`). Pixel-polling tests flaked repeatedly (roadmap item 18; it also hid a real 1-px frame bug).
- consequence: destructive if set; product shaped by tests; flakes.
- fix: fixtures outside binaries; golden display lists, event replay, simulated time; structured test interface in test builds.
- owner: no. confidence: verified.

### F-desktop-21
- kind: dead or unfinished
- what: the toolkit builds an accessibility tree every frame that nothing reads (`ui/core/lib/Accessibility.swift:66`); window menu, prompt and notice are in no tree; chooser buttons are pointer-only; fullscreen has no pointer exit; icons can't be moved by key (man BUGS).
- consequence: untested contract at per-frame cost; keyboard rule broken; no base for agents or screen readers.
- fix: export the tree from day one and drive UI tests through it; assert every action has a key path.
- owner: yes (scope). confidence: verified.

### F-desktop-22
- kind: two mechanisms / dead
- what: a second GPU renderer for the toolkit (`ui/gpu`) is requested only by test programs, which don't build (D193, D129, `docs/unported.md`). Mali-specific image rules surface in the compositor's client contract.
- consequence: large unexercised code; hardware constraints leak.
- fix: toolkit CPU only; compositor has one display list with CPU floor and GPU backends; buffer constraints come from an allocator.
- owner: yes. confidence: verified from docs.

### F-desktop-23
- kind: bug
- what: notices places slips assuming Deskbar is top right (`shell/notices/Main.swift:330`), against D244/D247; tiled and zoomed areas ignore corner panels, which then cover windows (man4/radharc BUGS).
- consequence: overlap.
- fix: compositor publishes each output's free work area; panels reserve space.
- owner: no. confidence: verified code; visual effect suspected.

### F-desktop-24
- kind: design mistake
- what: close request has no reply, so Cancel in an app's dialog can't cancel Restart and a hung app looks like one asking (D225; man4/deskbar BUGS). Services are killed with no time to finish (man/4/launcher BUGS).
- consequence: data loss; no upgrade or handoff.
- fix: close returns closed/asking/cancelled; `quit(deadline)` plus ordered stop.
- owner: yes. confidence: verified from docs.

## SDK, hot reload, runtime, tests

### F-desktop-25
- kind: bug
- what: `@HotState` hashes only the struct name and top-level `name:Type` text (`system/ipc/macros/HotStateMacro.swift` `layout`); the host compares only that hash.
- consequence: adding a field to a nested type runs new code on old bytes.
- fix: compiler-generated recursive layout fingerprint plus size check; test a nested change.
- owner: no. confidence: verified.
- later: decision 33 keeps the exact check and drops migration; a changed layout needs a new host (system §11.11).

### F-desktop-26
- kind: contradiction
- what: hot reload is tier-0 only (`man/2/hotreload` BUGS); the apps are tier 1 and plugins.md §4 calls that the expected case.
- consequence: no real app reloads.
- fix: one language profile; hot host in the app framework.
- owner: yes (scope). confidence: verified.

### F-desktop-27
- kind: dead or unfinished
- what: `HotFrame` is CPU pixels with key fields nothing writes (`sdk/hot/Hot.swift:14-30`, `sdk/examples/minimal/hot/Main.swift`); plugins.md says `update(state, events)`; game.md wants a per-program frame.
- consequence: three ABIs; no input, GPU or audio across reload.
- fix: one typed `update(state, events) → draw/sound` entry.
- owner: no. confidence: verified.

### F-desktop-28
- kind: bug
- what: the new image's initialisers run before exports and hash are checked (`system/ld/native/Linker.swift` around 247; `sdk/hot/native/Host.swift` `load`); refused images stay mapped.
- consequence: rejected code executes; leak per refusal.
- fix: validate before map and init.
- owner: no. confidence: verified order.

### F-desktop-29
- kind: two mechanisms
- what: manifest `reload` (an executable-memory grant, `system/launch/lib/Manifest.swift:426`) and `hot` (D195) both exist; no manifest uses `reload`. Host polls the file every 50 ms inside the frame path.
- consequence: unused broad privilege; polling.
- fix: keep launcher-made runnable images only; change event on the loop.
- owner: no. confidence: verified.

### F-desktop-30
- kind: dead or unfinished
- what: promised record/replay (plugins.md §2.3, game.md §9) isn't supportable: the loop renumbers and stamps events on append (`sdk/native/Loop.swift:155-171,253`); the hot host reads the clock.
- consequence: replay needs a protocol change later.
- fix: events are serialisable values with source time in one recorded order; simulation never reads the clock.
- owner: no. confidence: verified.

### F-desktop-31
- kind: design mistake
- what: no async operation on the loop, so a thread per subscription: `Route.swift`, `Theme.swift`, and each app's "thread + inbox + waker", with the idle follower copied between about and inspector; handles passed to threads as raw integers. No `stopListening`.
- consequence: locks in a single-loop model, leaks, retry wakeups.
- fix: every read is a cancellable submission completed on the loop.
- owner: no. confidence: verified.

### F-desktop-32
- kind: bug / design mistake
- what: theme following thread exits on first read error and never restarts after a compositor restart (`sdk/native/Theme.swift`); window recovery replays each setter by hand (`Window.swift` `reopen`), and one window failing to reopen retries every 20 ms forever.
- consequence: stale theme; every new property needs a replay line.
- fix: declarative window-state struct sent whole on open and reconnect; resumable subscriptions.
- owner: no. confidence: verified code; stuck case suspected.

### F-desktop-33
- kind: design mistake
- what: window setters are synchronous `try?` calls; a closed link triggers a blocking call (`sdk/native/Window.swift`).
- consequence: a hung compositor hangs every app; refusals vanish.
- fix: one-way state updates acknowledged in configure; errors as events.
- owner: no. confidence: verified.

### F-desktop-34
- kind: design mistake
- what: shared libraries with no stable ABI mean every system update breaks volume apps (`man/6/linkmap`, `man/2/dlfcn` BUGS); memory gain was weak (D124: target re-baselined to "no more than static").
- consequence: large loader/toolchain cost for little.
- fix: The owner decided on 2026-12-27 that shared libraries and in-process hot reload are in the first version. Keep shared libraries; with no stable ABI, rebuild together and refuse a mismatch by interface hash, naming what to rebuild (system §11.4).
- owner: decided by the owner 2026-12-27. confidence: verified from docs.

### F-desktop-35
- kind: two mechanisms
- what: parent-side PIE loader, `Sys` `Spawn.load` for fixed-address executables, and in-process dlopen loader; dlopen'd objects are missing from the object list.
- consequence: debugger/trace blind to hot images; behaviour differs by path.
- fix: PIE only, one loader core and registry with load events.
- owner: no. confidence: verified (debugger effect suspected).

### F-desktop-36
- kind: two mechanisms
- what: several report styles (`user/test/report/Report.swift`, `user/test/swift/Check.swift`, tier-1 checks, C, rc), verdicts by console grep (`kernel/tools/check-boot-uefi.sh`) despite D209/man6/test.
- consequence: wording changes break judging; failures look like timeouts.
- fix: one test library, one structured record, exit status.
- owner: no. confidence: verified.

### F-desktop-37
- kind: design mistake (test policy)
- what: `reload.module_10k` has no runner (`sdk/tests/hot/boot-reload.sh` unreferenced) yet performance.md says it is reported; most desktop budgets lack a running check on the current kernel (`docs/performance.md:65,86`); flaky checks are deleted by policy (CLAUDE.md:98).
- consequence: budgets are fiction; races lose their only detector.
- fix: budget without runner fails CI; quarantine with issue instead of delete.
- owner: yes. confidence: verified.

### F-desktop-38
- kind: dead or unfinished
- what: the product docs assume SDK surface that doesn't exist: audio, thread intents, gamepads, accessibility export, secure surfaces, per-window capture.
- consequence: retrofits change protocols.
- fix: reserve names in the protocol and intent model; build none until needed.
- owner: no. confidence: verified.

## Toolkit, theme, text

### F-desktop-39
- kind: doc drift
- what: `docs/theming.md` §2.2-2.6, §5.3, §8, §9, §13.3 describe parts from SDF primitives, per-theme icons, motion, effects, cursors, part cache; code has one flat style per part and widgets draw marks (`ui/core/lib/Choices.swift`, `Widgets.swift`). HDR units differ from D110.
- consequence: a rewrite from the doc builds a different system.
- fix: specify the code's model; list the rest as not planned.
- owner: yes (themable marks?). confidence: verified.

### F-desktop-40
- kind: design mistake
- what: `Theme.cqw` is a constant multiple of 12.8 px (`ui/theme/lib/Theme.swift:128`) used for menu width, icons, check marks, scrollbar.
- consequence: text scale and knobs don't scale them.
- fix: metric tokens from text size × scale.
- owner: no. confidence: verified (textscale effect inferred).

### F-desktop-41
- kind: two mechanisms / bug
- what: overrides are an in-memory `set` layer, knobs, contrast and a planned `/data/lib/layer` file (D108, D223); high-contrast fallback replaces the stack with `base` HC, silently dropping user layers (`R/lib/ThemeControl.swift` ~95-105).
- consequence: overrides lost on restart or under HC.
- fix: one persisted override file as top user layer, HC last, floor checked on the result, drop reported.
- owner: yes. confidence: verified.

### F-desktop-42
- kind: contradiction
- what: D091/D108 refuse a failing theme; D133/D223 and theming §6 draw it and report.
- consequence: no testable contract.
- fix: shipped failing theme breaks the build; user theme is drawn and reported.
- owner: yes. confidence: verified.

### F-desktop-43
- kind: bug
- what: colour expressions recurse per suffix (`ui/theme/lib/Resolve.swift:381`) with no visible bound; parser not fuzzed (D223 Costs).
- consequence: a long value in a 256 KiB file may overflow the compositor's stack.
- fix: one shade and one alpha, iterative; fuzz.
- owner: no. confidence: suspected.

### F-desktop-44
- kind: design mistake
- what: kit widget ids are index paths (`body.0.1`); a conditional view shifts them; duplicates share state silently; hash collisions unhandled (`ui/core/lib/UI.swift:447`).
- consequence: focus, scroll, caret, undo jump between widgets.
- fix: structural stable ids plus keys; debug asserts.
- owner: no. confidence: verified (symptom inferred).

### F-desktop-45
- kind: design mistake
- what: input is per-frame edge flags judged against the previous frame's rects; the loop forces extra frames to settle (`ui/kit/platform/Run.swift`).
- consequence: lost or misdirected clicks, wasted frames.
- fix: ordered event queue hit-tested against the shown tree.
- owner: no. confidence: design verified; loss inferred.

### F-desktop-46
- kind: design mistake / bug
- what: one UI struct holds all widget, alert, menu, list state; separate field and area histories plus tracker's; `areaHistories` is never pruned (`UI.swift:567-573`).
- consequence: untestable; leak; a reused id inherits stale undo.
- fix: split core from widget state; one history type tied to slot lifetime.
- owner: no. confidence: verified.

### F-desktop-47
- kind: bug
- what: a full glyph atlas is cleared mid-frame while emitted quads reference it (`text/atlas/lib/Atlas.swift:120-168`); the field atlas is created 256 px (`Run.swift:433`) and its parameter name collides with texel size.
- consequence: garbled glyphs on overflow; thrash at high scale.
- fix: never evict in-use entries (grow or add page); size from scale.
- owner: no. confidence: path verified; symptom suspected.

### F-desktop-48
- kind: language/design workaround
- what: the menu bar is laid out at y = −16384 as a second surface (`ui/core/lib/Menus.swift:165`).
- consequence: coordinate hack leaks into damage and input.
- fix: multiple roots per frame.
- owner: no. confidence: verified.

### F-desktop-49
- kind: doc drift / unfinished
- what: `ui/kit/lib/Kit.swift:6,13` promise async handlers; `ActionHandler.run` is synchronous; the `running` queue is effectively dead.
- consequence: blocking work freezes the UI.
- fix: decide the concurrency model first; async handlers with busy/cancel.
- owner: no. confidence: verified.

### F-desktop-50
- kind: contradiction
- what: standard menu order (hig G8) isn't enforced; the kit appends only Help (`Menus.swift:192`).
- consequence: apps drift.
- fix: kit owns standard menus.
- owner: no. confidence: verified.

### F-desktop-51
- kind: bug / unfinished
- what: script is never passed to the shaper (`text/layout/lib/TextLayout.swift:67` → default `latn`, `Shaper.swift:136`); no bidi or complex scripts (`man/2/text` BUGS).
- consequence: Greek/Cyrillic features may be missed; bidi retrofit changes caret and layout APIs.
- fix: itemise by script; keep APIs run/cluster based; decide scope.
- owner: yes. confidence: call verified; effect suspected.

### F-desktop-52
- kind: two mechanisms
- what: three line breakers: typesetter (UAX 14), `Alert.swift:181` (spaces only), `R/lib/Prompt.swift:362` (columns).
- consequence: inconsistent wrapping.
- fix: one layout engine.
- owner: no. confidence: verified.

### F-desktop-53
- kind: design mistake
- what: linear glyph scan per break and per caret boundary; fields recompute boundaries every frame (`TextLayout.swift:78`, `Widgets.swift:432`); fields store scalar indices while movement is by grapheme.
- consequence: long text stalls frames; caret bugs.
- fix: cached cluster index; one position type.
- owner: no. confidence: verified; ligature caret suspected.

### F-desktop-54
- kind: design mistake
- what: font size limits live in the compositor's loader, not the parser; cmap format-12 enumeration uses a file-supplied group count (`text/opentype/lib/Font.swift:149,367`).
- consequence: another consumer is unprotected; possible stall.
- fix: limits in the parser API; clamp; fuzz.
- owner: no. confidence: suspected.

### F-desktop-55
- kind: two mechanisms
- what: straight-alpha float compositing for images and premultiplied integer linear-light elsewhere.
- consequence: edge colour differences, two paths.
- fix: premultiplied linear after decode.
- owner: no. confidence: verified.

### F-desktop-56
- kind: design mistake
- what: commands are on Alt (D229), which is terminal Meta.
- consequence: special cases in terminal/vt.
- fix: decide modifier once, before the toolkit (recommend keep Alt, terminal sends Meta on a documented escape).
- owner: yes. confidence: suspected.

## Shell and apps

### F-desktop-57
- kind: design mistake (missing primitive)
- what: a program can't be handed the terminal or signalled: rc relays each descriptor through threads, "notes" are domain kills with code 130 (`shell/rc/native/System.swift:606`), input is lent and taken back (`Terminal.swift`).
- consequence: `fn sig*` useless in children, Delete kills anything, many ordering BUGS.
- fix: one shareable stream object with interrupt delivery, designed before rc.
- owner: yes. confidence: verified.
- Verification (second reading, 2026-12-27): confirmed.

### F-desktop-58
- kind: dead or unfinished
- what: vt has no pty: its default `rc -i` can't be typed to (`man/1/vt:49`), no resize, modifiers lost.
- consequence: vt unusable interactively.
- fix: build vt and terminal on F-57's stream (raw/cooked, size, resize); test by typing into a child shell.
- owner: yes. confidence: verified from doc and code.

### F-desktop-59
- kind: two mechanisms
- what: three launch paths with their own stdio/namespace setup (rc, `shell/terminal/Main.swift:352`, `shell/vt/Main.swift:155`).
- consequence: rights and environment drift.
- fix: one SDK `spawn`.
- owner: no. confidence: verified.

### F-desktop-60
- kind: bug
- what: chords exits 0 on revocation and on any channel end (`shell/chords/Main.swift:49,85`), so `restart on-failure` leaves chords dead after a compositor crash; others silently keep stale data on EOF.
- consequence: global keys vanish.
- fix: one rule: reconnect on server loss; revocation distinct; boot test that kills the compositor.
- owner: no. confidence: code verified; runtime effect suspected.

### F-desktop-61
- kind: design mistake
- what: every caller of launcher `start` must remember `passFocus`; a start/show ordering race caused "close ran on" (freeze.md issue 15); `Recent` is read-modify-written by two programs.
- consequence: focus bugs, races, lost updates.
- fix: `start` carries the focus token and is one atomic activate; one owner of recents.
- owner: no. confidence: verified from docs; lost update suspected.

### F-desktop-62
- kind: design mistake
- what: a user chord map replaces all defaults (`shell/chords/lib/ChordMap.swift:113`).
- consequence: one custom chord removes the rest.
- fix: overlay with explicit unbind.
- owner: yes. confidence: verified.

### F-desktop-63
- kind: design mistake
- what: tracker appends plumb rules at run time only if `folder` is absent (`shell/tracker/Main.swift:452`).
- consequence: partial rules; lost on plumber restart (inferred).
- fix: rules declared in manifests.
- owner: no. confidence: code verified.

### F-desktop-64
- kind: two mechanisms
- what: memory use from two sources (`shell/deskbar/Main.swift:122`, `shell/about/Main.swift:90`); /proc status parsed twice; `man` uses a built index while `guide` parses boot pages only; rc quoting has two parsers and four writers (roadmap component review).
- consequence: differing numbers, missing app manuals, quoting bugs.
- fix: one library for each.
- owner: no. confidence: verified / quoting from docs.

### F-desktop-65
- kind: bug
- what: `shell/scripts/start:10` runs `test -e`, but no `test` is built (`kernel/shell.cmake:34-37`).
- consequence: the focus pass never runs.
- fix: fix the minimum tool set first; test every shipped script.
- owner: yes (tool set). confidence: verified code; runtime suspected.

### F-desktop-66
- kind: dead or unfinished
- what: the current kernel has no console `shell`, kbdfs-driven console or layout service in some images (`man/8/shell:63`, `man/4/master-stack:61`) while manifests, D97 and `tile` remain.
- consequence: features specified but not shipped.
- fix: decide console shell; build the default layout into the compositor with provider override.
- owner: yes. confidence: suspected (image contents not checked).

### F-desktop-67
- kind: two mechanisms
- what: window memory is both the compositor's `Frames:<app>` and tracker's `Tracker:Frame` attribute (D116); two windows of one app share one frame.
- consequence: two restore paths.
- fix: one `key → frame` API, app supplies the key.
- owner: yes. confidence: verified.

## Cross-cutting

### F-desktop-68
- kind: doc drift
- what: (a) man4/radharc BUGS "There is one output" and "no deadline profile" against its own body; (b) two manifests for the compositor (`kernel/manifests/radharc`, `R/radharc.manifest`) differing in mounts, GPU entrance, stack; its man page shows a third; (c) `R/README.md` says no direct scanout or accessibility; (d) `man/1/rc`, `man/1/terminal` "keys don't repeat", `man/2/sdk` "no drag and drop, all 1×", `man/2/kit:155`, `man/1/reboot` vs `man/8/reboot`; (e) D111/D199 old Return/Deny order vs hig G4 and code; hig.md G3 "no app uses alerts"; D092 still lists Wasm (reversed by D176); D113/D115 superseded. Identifiers mix todhchai, vectraos, croi, athanor, td_.
- consequence: anyone specifying from the docs resurrects removed behaviour.
- fix: new docs state current behaviour only; limitations live as tracked issues with tests; one prefix; one manifest per service.
- owner: no. confidence: verified for (a)-(c) and dialog order; others per helper reading.

### F-desktop-69
- kind: language workaround
- what: byte-wise string comparison to avoid Unicode tables (`R/Main.swift`, `Attention.swift`, D113), arrays-of-pairs for lack of hashing, `@unchecked Sendable` boxes, `takeChannel().release()` + `Handle(raw:)` to move handles into threads, tier split duplicating Log, Taylor-series trig, hand-rolled hash tables.
- consequence: none of these belongs in the design.
- fix: require from Vestra/its library: maps without heap surprises, allocation-free string equality, movable linear handles, layout reflection, typed dynamic symbol import.
- owner: no. confidence: verified.

### F-desktop-72
- kind: dead or unfinished
- what: an image loaded at run time may not have thread-local storage (`system/ld/native/Linker.swift` `link`; `man/2/hotreload` BUGS).
- consequence: ordinary code cannot be moved into a reloadable image.
- fix: one TLS model whose blocks are allocated at load for every thread (system §11.5).
- owner: no. confidence: verified.
- later: decision 33 keeps the restriction: a loaded image has no thread-local storage, by design (system §11.5).

### F-desktop-73
- kind: design mistake
- what: reload state is one 1 MiB block at a fixed address, which must be `BitwiseCopyable`; the image's globals are lost, and code is called through raw C pointers looked up by string (`sdk/hot/native/Host.swift`).
- consequence: programs must be written around reload; libraries cannot be reloaded at all.
- fix: heap and interior-mutable statics survive; typed entry table; libraries reload (system §11.11).
- owner: no. confidence: verified.
- later: decision 33 supersedes the fix above: a reloadable image has no changeable statics, and libraries linked with a program are replaced by restart (system §11.11).
- later still: the owner had not been told that 33 stopped libraries reloading. Libraries reload by generation, with their changeable statics kept in place; a layout change still needs a restart (system §11.11, the note on 33 in open-decisions.md).

## Not covered

- Compositor: most of `R/Main.swift`, `Scene.swift`, `Prompt.swift`, `Display.swift`, `Capture.swift`, `gpu/`, shaders and all `R/tests` were sampled or unread; behaviour rests largely on `man/4/radharc` and man/5. D-records for the compositor were sampled (D116, D118, D120, D213, D214, D246) or not read.
- Toolkit/text: TextArea, Table, ColumnWidths, ListKeys, MenuLetters, KitFrame bodies; icon generator; UIGPU; msdf, CFF, most of shaper and raster; `docs/design/hig-audit.md` (skimmed only); storyboard; theme files beyond one.
- SDK/runtime: parts of `Window.swift`; `system/ld` beyond the load path; `system/sys/floor`; most `user/test/swift` suites; `docs/audio.md`, `architecture.md`.
- Shell: bodies of rc's parser and interpreter (no grammar check against code), `Commands.swift`, tracker views and most of its library, vt parser/screen, terminal library, drive, all shell tests.
- `docs/apps.md` was read only as summarised (proposed, V11-V16). `docs/review.md` and `roadmap.md` by grep and sections; git log by filtered recent subjects.
- No GPL/LGPL source and nothing under chinese-wall was read.
